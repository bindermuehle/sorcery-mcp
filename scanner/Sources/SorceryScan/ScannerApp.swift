// The camera window: preview with the detected card outline, the recognized card, and the list
// of scanned cards. The list goes into the library (the database the MCP server and
// sorcery-entry use) only when asked, or is copied as text.

import AppKit
import AVFoundation
import CoreImage
import SwiftUI


final class ScanModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var devices: [AVCaptureDevice] = []
    @Published var deviceID: String = "" { didSet { if deviceID != oldValue { startCamera() } } }
    @Published var quad: Quad?
    @Published var result: Recognition?
    @Published var layers: [String] = ["owned"]
    @Published var layer = "owned"
    @Published var autoAdd = true
    @Published var list = ScanList()
    var scanned: [ScannedCard] { list.entries }
    /// The last thing that happened, e.g. "+1 Blink".
    @Published var status = ""
    @Published var confirmClear = false
    /// The card scanned last: ↑ and ↓ change its count, for several copies of one card.
    @Published var lastCard: String?
    /// The finish of the last scanned copy: F switches it.
    @Published var lastFoil = false
    /// New scans are foil copies, for scanning a batch of foils.
    @Published var foilMode = false
    @Published var problem: String?

    /// Where "Add to library" goes: chosen in Collection settings.
    @Published var config = CollectionConfig.load()
    @Published var showingSettings = false
    private(set) var collection: CardCollection?
    var hasLibrary: Bool { collection != nil }
    var collectionTitle: String { collection?.title ?? "none" }

    var total: Int { list.total }

    /// "N Name" lines in scan order: pastes into Claude, sorcery-entry's lists or deck sites.
    var listText: String { list.text }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "frames")
    private var recognizer: Recognizer?
    private var store: Store?
    private var busy = false
    private var lastFrame = Date.distantPast

    private var autoAdder = AutoAdder()
    /// The card in view was just added and hasn't been taken away: show how to add another copy.
    @Published var waitingForRemoval = false
    private var lastCardSeen = Date.distantPast
    /// Every change to the list, so ⌘Z can reverse scans, ↑/↓ and the −/+ buttons alike.
    /// Every change to the list (scans, ↑/↓, −/+, F), so ⌘Z can reverse each.
    private var undoStack: [Change] = []

    private enum Change {
        case count(card: String, foil: Bool, delta: Int)
        case finish(card: String, fromFoil: Bool)
    }

    override init() {
        super.init()
        do {
            recognizer = Recognizer(index: try FingerprintIndex.load())
        } catch {
            problem = "\(error)"
        }
        // Without a sorcery-mcp database (and no web collection) the list can only be copied as text.
        store = try? Store()
        useCollection(config)
        loadList()
        refreshDevices()
    }

    private func loadList() {
        list = ScanList.load()
        if !list.isEmpty { status = "Restored the list from last time: \(total) cards" }
    }

    func refreshDevices() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.continuityCamera, .external, .builtInWideAngleCamera],
            mediaType: .video, position: .unspecified
        )
        devices = discovery.devices
        // Prefer the iPhone: it has the better camera.
        let preferred = devices.first { $0.deviceType == .continuityCamera } ?? devices.first
        if deviceID.isEmpty, let d = preferred { deviceID = d.uniqueID }
    }

    func startCamera() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                DispatchQueue.main.async { self.problem = "No camera access. Allow it in System Settings → Privacy & Security → Camera." }
                return
            }
            self.queue.async { self.configure() }
        }
    }

    private func configure() {
        guard let device = AVCaptureDevice(uniqueID: deviceID), let input = try? AVCaptureDeviceInput(device: device) else { return }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        if !session.isRunning { session.startRunning() }
    }

    // Runs on `queue`. Late frames are dropped while one is being recognized.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !busy, Date().timeIntervalSince(lastFrame) > 0.12,
              let recognizer, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        busy = true
        lastFrame = Date()
        defer { busy = false }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let r = try? recognizer.recognize(image) else { return }
        DispatchQueue.main.async { self.handle(r) }
    }

    private func handle(_ r: Recognition) {
        quad = r.quad
        let now = Date()
        if r.quad != nil || r.card != nil {
            lastCardSeen = now
            result = r
        } else if now.timeIntervalSince(lastCardSeen) >= autoAdder.rearmAfter {
            result = nil
        }
        // Recognize and track even with automatic adding off, so Space-added cards count too.
        let toAdd = autoAdder.observe(card: r.card, cardInView: r.quad != nil, at: now)
        if autoAdd, let card = toAdd { put(card) }
        waitingForRemoval = autoAdder.waitingForRemoval
    }

    /// Adds one scanned copy to the list by hand (Space, 1–3).
    func add(_ card: String) {
        autoAdder.added(card)
        put(card)
    }

    private func put(_ card: String) {
        adjust(card, by: 1, foil: foilMode)
        lastCard = card
        lastFoil = foilMode
        status = "+1 \(card)\(foilMode ? " (Foil)" : "")"
        NSSound(named: "Tink")?.play()
    }

    func qty(_ card: String, foil: Bool = false) -> Int { list.qty(card, foil: foil) }

    /// A change made by hand: kept for undo.
    func adjust(_ card: String, by delta: Int, foil: Bool = false) {
        let before = qty(card, foil: foil)
        change(card, by: delta, foil: foil)
        let done = qty(card, foil: foil) - before
        if done != 0 { undoStack.append(.count(card: card, foil: foil, delta: done)) }
    }

    /// ↑ / ↓: another copy of the last scanned card, or one less.
    func bumpLast(_ delta: Int) {
        guard let card = lastCard else { return }
        adjust(card, by: delta, foil: lastFoil)
        status = "\(card)\(lastFoil ? " (Foil)" : ""): \(qty(card, foil: lastFoil)) in the list"
    }

    /// F: the last scanned copy is foil after all (or normal after all).
    func toggleLastFoil() {
        guard let card = lastCard, qty(card, foil: lastFoil) > 0 else { return }
        list.switchFinish(card, from: lastFoil, count: 1)
        list.save()
        undoStack.append(.finish(card: card, fromFoil: lastFoil))
        lastFoil.toggle()
        status = "\(card): one copy is \(lastFoil ? "foil" : "normal")"
    }

    /// The whole line switches between normal and foil.
    func toggleFoil(_ entry: ScannedCard) {
        for _ in 0..<entry.qty { undoStack.append(.finish(card: entry.card, fromFoil: entry.foil)) }
        list.switchFinish(entry.card, from: entry.foil)
        list.save()
        if entry.card == lastCard && entry.foil == lastFoil { lastFoil.toggle() }
    }

    private func change(_ card: String, by delta: Int, foil: Bool = false) {
        list.change(card, by: delta, foil: foil)
        list.save()
    }

    /// Space: add the recognized card, or the best guess when unsure.
    func addCurrent() {
        if let card = result?.card ?? result?.best?.card { add(card) }
    }

    func addGuess(_ i: Int) {
        guard let r = result, i < r.candidates.count else { return }
        add(r.candidates[i].card)
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        // The card usually still lies in view: it is not added again until it was taken away,
        // otherwise undoing a double count would put it straight back.
        switch last {
        case .count(let card, let foil, let delta):
            change(card, by: -delta, foil: foil)
            status = "undo: \(card)\(foil ? " (Foil)" : "") now \(qty(card, foil: foil))"
        case .finish(let card, let fromFoil):
            list.switchFinish(card, from: !fromFoil, count: 1)
            list.save()
            if card == lastCard { lastFoil = fromFoil }
            status = "undo: one \(card) is \(fromFoil ? "foil" : "normal") again"
        }
    }

    func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(listText + "\n", forType: .string)
        status = "Copied \(scanned.count) lines (\(total) cards)"
    }

    /// Switches to the chosen collection and loads its layers.
    func useCollection(_ config: CollectionConfig) {
        self.config = config
        config.save()
        collection = config.kind == .sorceryMCP ? store.map(LibraryCollection.init(store:)) : config.remoteCollection()
        layers = ["owned"]
        layer = "owned"
        guard let collection else { return }
        Task { @MainActor in
            do {
                try await collection.refresh()
                let found = try await collection.layers()
                if !found.isEmpty { layers = found; layer = found[0] }
            } catch {
                status = "\(error)"
            }
        }
    }

    /// Adds the whole list to the chosen layer of the collection, then empties the list so it
    /// can't be added twice. sorcery-mcp writes it in one transaction.
    func addToLibrary() {
        guard let collection, !scanned.isEmpty else { return }
        let cards = scanned, layer = layer
        status = "Adding…"
        Task { @MainActor in
            do {
                status = try await collection.add(cards, layer: layer) + " The list is empty again."
                clear()
            } catch {
                status = "Not added: \(error)"
            }
        }
    }

    func clear() {
        list = ScanList()
        undoStack = []
        lastCard = nil
        list.save()
    }
}

// MARK: - preview with outline

final class PreviewView: NSView {
    let previewLayer: AVCaptureVideoPreviewLayer
    let outline = CAShapeLayer()

    init(session: AVCaptureSession) {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.videoGravity = .resizeAspect
        layer?.addSublayer(previewLayer)
        outline.fillColor = NSColor.clear.cgColor
        outline.lineWidth = 4
        layer?.addSublayer(outline)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        previewLayer.frame = bounds
        outline.frame = bounds
    }

    func show(_ quad: Quad?, recognized: Bool) {
        guard let q = quad else { outline.path = nil; return }
        // Vision: origin bottom-left. Capture device points: origin top-left.
        let pts = [q.topLeft, q.topRight, q.bottomRight, q.bottomLeft].map {
            previewLayer.layerPointConverted(fromCaptureDevicePoint: CGPoint(x: $0.x, y: 1 - $0.y))
        }
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        outline.path = path
        outline.strokeColor = (recognized ? NSColor.systemGreen : NSColor.systemYellow).cgColor
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    let quad: Quad?
    let recognized: Bool

    func makeNSView(context: Context) -> PreviewView { PreviewView(session: session) }
    func updateNSView(_ view: PreviewView, context: Context) { view.show(quad, recognized: recognized) }
}

// MARK: - window

struct ScannerView: View {
    @StateObject var model = ScanModel()

    var body: some View {
        HStack(spacing: 0) {
            CameraPreview(session: model.session, quad: model.quad, recognized: model.result?.card != nil)
                .frame(minWidth: 560, minHeight: 420)
            Divider()
            side.frame(width: 330).padding(12)
        }
        .onAppear { if model.problem == nil { model.startCamera() } }
    }

    var side: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let p = model.problem {
                Text(p).foregroundStyle(.red).textSelection(.enabled)
            }
            Picker("Camera", selection: $model.deviceID) {
                ForEach(model.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            Toggle("Add to the list automatically", isOn: $model.autoAdd)
            Toggle("Scanning foils (new scans are foil)", isOn: $model.foilMode)
            HStack {
                Text("Collection: \(model.collectionTitle)").font(.caption)
                Spacer()
                Button("Change…") { model.showingSettings = true }.font(.caption)
            }
            Divider()
            current
            Spacer(minLength: 4)
            HStack {
                Button("Add to list (Space)") { model.addCurrent() }.keyboardShortcut(.space, modifiers: [])
                Button("Undo (⌘Z)") { model.undo() }.keyboardShortcut("z", modifiers: .command)
            }
            if let last = model.lastCard {
                HStack {
                    Text("Last scanned: \(last)\(model.lastFoil ? " ✦" : "") × \(model.qty(last, foil: model.lastFoil))").bold().lineLimit(1)
                    Spacer()
                    Button("−") { model.bumpLast(-1) }.keyboardShortcut(.downArrow, modifiers: [])
                    Button("+") { model.bumpLast(1) }.keyboardShortcut(.upArrow, modifiers: [])
                    Button(model.lastFoil ? "Normal (F)" : "Foil (F)") { model.toggleLastFoil() }
                        .keyboardShortcut("f", modifiers: [])
                }
                // The same with the + and − keys. Hidden: one shortcut per button.
                Group {
                    Button("") { model.bumpLast(1) }.keyboardShortcut("+", modifiers: [])
                    Button("") { model.bumpLast(1) }.keyboardShortcut("=", modifiers: [])
                    Button("") { model.bumpLast(-1) }.keyboardShortcut("-", modifiers: [])
                }
                .frame(width: 0, height: 0).opacity(0)
                Text("More copies of it? ↑ adds one, ↓ removes one. F: it's a foil (or not).").font(.caption2).foregroundStyle(.secondary)
            }
            if model.waitingForRemoval {
                Text("Already on the list. Take it away for a moment to scan it again, or press ↑ for another copy.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Divider()
            Text("Scanned: \(model.total) cards, \(model.scanned.count) different").font(.headline)
            List {
                // Newest first, so the last scan is always visible.
                ForEach(model.scanned.reversed()) { c in
                    HStack {
                        Text("\(c.qty)").monospacedDigit().frame(width: 26, alignment: .trailing)
                        Text(c.card)
                        if c.foil { Text("✦ Foil").font(.caption).foregroundStyle(.purple) }
                        Spacer()
                        Button(c.foil ? "Normal" : "Foil") { model.toggleFoil(c) }.buttonStyle(.borderless).font(.caption)
                        Button("−") { model.adjust(c.card, by: -1, foil: c.foil) }.buttonStyle(.borderless)
                        Button("+") { model.adjust(c.card, by: 1, foil: c.foil) }.buttonStyle(.borderless)
                    }
                }
            }
            .frame(minHeight: 160)
            if model.hasLibrary {
                HStack {
                    Picker("Layer", selection: $model.layer) {
                        ForEach(model.layers, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    Button("Add to \(model.collectionTitle)") { model.addToLibrary() }
                }
                .disabled(model.scanned.isEmpty)
            }
            HStack {
                Button("Copy as text") { model.copyText() }
                Button("Clear…") { model.confirmClear = true }
            }
            .disabled(model.scanned.isEmpty)
        }
        .sheet(isPresented: $model.showingSettings) {
            CollectionSettingsView(
                config: model.config,
                localDescription: "The sorcery-mcp database on this Mac. Added cards also go to the iPhone app's copy in iCloud Drive."
            ) { model.useCollection($0) }
        }
        .confirmationDialog("Clear the scanned list?", isPresented: $model.confirmClear) {
            Button("Clear \(model.total) cards", role: .destructive) { model.clear() }
        }
    }

    @ViewBuilder var current: some View {
        if let r = model.result, let best = r.best {
            HStack(alignment: .top, spacing: 10) {
                if let img = NSImage(contentsOf: imageURL(r.candidates.first { $0.card == (r.card ?? best.card) }?.slug ?? best.slug)) {
                    Image(nsImage: img).resizable().scaledToFit().frame(width: 110)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if let card = r.card {
                        Text(card).font(.title3.bold())
                        Text(r.ocrConfirmed ? "name read on the card" : "matched by image").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Not sure").font(.title3.bold()).foregroundStyle(.orange)
                        Text("Pick one:").font(.caption)
                        ForEach(Array(r.candidates.prefix(3).enumerated()), id: \.offset) { i, c in
                            Button("\(i + 1)  \(c.card)") { model.addGuess(i) }
                                .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [])
                        }
                    }
                    Text(String(format: "distance %.2f, gap %.2f", best.distance, r.margin.isFinite ? r.margin : 0))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        } else {
            Text(model.quad == nil ? "Put one card on a white surface, e.g. a sheet of paper" : "Looking…")
                .foregroundStyle(.secondary)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Otherwise the app keeps running without a window, and opening it again shows nothing.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ScannerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        // Started from Terminal without a bundle launch: make it a normal app with a Dock icon.
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApplication.shared.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Sorcery Scanner") { ScannerView() }
    }
}

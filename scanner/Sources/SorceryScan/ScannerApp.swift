// The camera window: preview with the detected card outline, the recognized card, and the list
// of scanned cards. The list goes into the library (the database the MCP server and
// sorcery-entry use) only when asked, or is copied as text.

import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// The pile a scanned copy goes to, shown big over the camera for a moment.
struct PileSign: Equatable {
    let id = UUID()
    let card: String
    let foil: Bool
    let trade: Bool
}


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
    /// When the collection's local copy was loaded (sorcery-db's export); nil when asked live.
    @Published var asOf: Date?
    /// The pile of the copy scanned last, while it is shown.
    @Published var sign: PileSign?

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
        announce(card, foil: foilMode)
    }

    // MARK: piles

    /// The collection keeps a trade list (sorcery-db): each copy goes to the collection or the
    /// trade pile, the last copies of a card to trade.
    func split(_ entry: ScannedCard) -> (collection: Int, trade: Int)? {
        collection?.tradeCopies(entry.card, foil: entry.foil, scanned: entry.qty).map { (entry.qty - $0, $0) }
    }

    /// The whole list's piles; nil without a trade list.
    var piles: (collection: Int, trade: Int)? {
        let splits = scanned.compactMap(split)
        guard !splits.isEmpty else { return nil }
        return (splits.reduce(0) { $0 + $1.collection }, splits.reduce(0) { $0 + $1.trade })
    }

    /// A copy was added: say which pile it goes to, on the screen and by sound, so the cards can
    /// be sorted without looking. The first scan of a new list loads sorcery-db's export again
    /// if it is older than two minutes, as cards may have been booked elsewhere meanwhile.
    private func announce(_ card: String, foil: Bool) {
        let copy = qty(card, foil: foil)
        guard let collection, let asOf, total == 1, Date().timeIntervalSince(asOf) > 120 else {
            showPile(card, foil: foil, copy: copy)
            return
        }
        status = "Loading \(collection.title)…"
        Task { @MainActor in
            do {
                try await collection.refresh()
                status = "+1 \(card)\(foil ? " (Foil)" : "")"
            } catch {
                status = "Using the copy from \(asOf.formatted(date: .omitted, time: .shortened)): \(error)"
            }
            self.asOf = collection.asOf
            showPile(card, foil: foil, copy: copy)
        }
    }

    private func showPile(_ card: String, foil: Bool, copy: Int) {
        guard let trade = collection?.isTrade(card, foil: foil, copy: copy) else {
            sign = nil
            NSSound(named: "Tink")?.play()
            return
        }
        let shown = PileSign(card: card, foil: foil, trade: trade)
        sign = shown
        NSSound(named: trade ? "Submarine" : "Tink")?.play()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.sign?.id == shown.id { self?.sign = nil }
        }
    }

    /// Which pile the `copy`-th copy, about to be taken off the list, lies on; "" without a trade list.
    private func pileOf(_ card: String, foil: Bool, copy: Int) -> String {
        guard let trade = collection?.isTrade(card, foil: foil, copy: copy) else { return "" }
        return trade ? ", take it from the trade pile" : ", take it from the collection pile"
    }

    /// The −/+ buttons in the list: one copy less or more of that line.
    func bump(_ entry: ScannedCard, by delta: Int) {
        let before = qty(entry.card, foil: entry.foil)
        let note = delta < 0 ? pileOf(entry.card, foil: entry.foil, copy: before) : ""
        adjust(entry.card, by: delta, foil: entry.foil)
        status = "\(entry.card)\(entry.foil ? " (Foil)" : ""): \(qty(entry.card, foil: entry.foil)) in the list\(note)"
        if delta > 0 { announce(entry.card, foil: entry.foil) }
    }

    /// Loads the collection's local copy again (sorcery-db's export).
    func refreshCollection() {
        guard let collection else { return }
        status = "Loading \(collection.title)…"
        Task { @MainActor in
            do {
                try await collection.refresh()
                status = "Loaded \(collection.title)"
            } catch {
                status = "\(error)"
            }
            asOf = collection.asOf
        }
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
        bump(ScannedCard(card: card, qty: qty(card, foil: lastFoil), foil: lastFoil), by: delta)
    }

    /// F: the last scanned copy is foil after all (or normal after all).
    func toggleLastFoil() {
        guard let card = lastCard, qty(card, foil: lastFoil) > 0 else { return }
        list.switchFinish(card, from: lastFoil, count: 1)
        list.save()
        undoStack.append(.finish(card: card, fromFoil: lastFoil))
        lastFoil.toggle()
        status = "\(card): one copy is \(lastFoil ? "foil" : "normal")"
        // Normal and foil copies have their own limit: the pile may change.
        let copy = qty(card, foil: lastFoil)
        if collection?.isTrade(card, foil: lastFoil, copy: copy) != nil { showPile(card, foil: lastFoil, copy: copy) }
    }

    /// The whole line switches between normal and foil.
    func toggleFoil(_ entry: ScannedCard) {
        for _ in 0..<entry.qty { undoStack.append(.finish(card: entry.card, fromFoil: entry.foil)) }
        list.switchFinish(entry.card, from: entry.foil)
        list.save()
        if entry.card == lastCard && entry.foil == lastFoil { lastFoil.toggle() }
        let moved = ScannedCard(card: entry.card, qty: qty(entry.card, foil: !entry.foil), foil: !entry.foil)
        status = "\(moved.card) is \(moved.foil ? "foil" : "normal")"
        if let s = split(moved) { status += ": \(s.collection) collection, \(s.trade) trade" }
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
            let note = delta > 0 ? pileOf(card, foil: foil, copy: qty(card, foil: foil)) : ""
            change(card, by: -delta, foil: foil)
            status = "undo: \(card)\(foil ? " (Foil)" : "") now \(qty(card, foil: foil))\(note)"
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
        asOf = collection?.asOf
        guard let collection else { return }
        Task { @MainActor in
            do {
                try await collection.refresh()
                let found = try await collection.layers()
                if !found.isEmpty { layers = found; layer = found[0] }
            } catch {
                status = "\(error)"
            }
            asOf = collection.asOf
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
            asOf = collection.asOf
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
                .overlay(alignment: .top) {
                    if let sign = model.sign { pileSign(sign).padding(.top, 24) }
                }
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
            if let asOf = model.asOf {
                HStack {
                    Text("As of \(asOf.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { model.refreshCollection() }.font(.caption)
                }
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
            if let piles = model.piles {
                HStack(spacing: 12) {
                    Text("Collection \(piles.collection)").foregroundStyle(.green)
                    Text("Trade \(piles.trade)").foregroundStyle(.orange)
                }
                .font(.subheadline.bold())
            }
            List {
                // Newest first, so the last scan is always visible.
                ForEach(model.scanned.reversed()) { c in
                    HStack {
                        Text("\(c.qty)").monospacedDigit().frame(width: 26, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack {
                                Text(c.card)
                                if c.foil { Text("✦ Foil").font(.caption).foregroundStyle(.purple) }
                            }
                            if let s = model.split(c) { splitText(s).font(.caption2) }
                        }
                        Spacer()
                        Button(c.foil ? "Normal" : "Foil") { model.toggleFoil(c) }.buttonStyle(.borderless).font(.caption)
                        Button("−") { model.bump(c, by: -1) }.buttonStyle(.borderless)
                        Button("+") { model.bump(c, by: 1) }.buttonStyle(.borderless)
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

    /// "1 collection · 2 trade", leaving out a pile without copies.
    func splitText(_ s: (collection: Int, trade: Int)) -> Text {
        let keep = Text("\(s.collection) collection").foregroundColor(.green)
        let trade = Text("\(s.trade) trade").foregroundColor(.orange)
        if s.trade == 0 { return keep }
        if s.collection == 0 { return trade }
        return keep + Text(" · ").foregroundColor(.secondary) + trade
    }

    func pileSign(_ sign: PileSign) -> some View {
        VStack(spacing: 2) {
            Text(sign.trade ? "TRADE" : "COLLECTION").font(.system(size: 44, weight: .heavy))
            Text("\(sign.card)\(sign.foil ? " ✦ Foil" : "")").font(.title3.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .background((sign.trade ? Color.orange : Color.green).opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 8)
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

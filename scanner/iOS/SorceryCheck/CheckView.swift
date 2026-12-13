// The screen: camera with the card outline, the collection's age on top, the verdict below.

import AVFoundation
import SwiftUI
import UIKit

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    let outline = CAShapeLayer()

    init(session: AVCaptureSession) {
        super.init(frame: .zero)
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        outline.fillColor = UIColor.clear.cgColor
        outline.lineWidth = 4
        layer.addSublayer(outline)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        outline.frame = bounds
        // The app is portrait only; the camera delivers landscape frames.
        if let c = previewLayer.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
    }

    func show(_ quad: Quad?, recognized: Bool) {
        guard let q = quad else { outline.path = nil; return }
        // Vision: origin bottom-left of the frame. Capture device points: origin top-left. The
        // conversion accounts for the rotation and the cropping of the preview.
        let pts = [q.topLeft, q.topRight, q.bottomRight, q.bottomLeft].map {
            previewLayer.layerPointConverted(fromCaptureDevicePoint: CGPoint(x: $0.x, y: 1 - $0.y))
        }
        let path = CGMutablePath()
        path.addLines(between: pts)
        path.closeSubpath()
        outline.path = path
        outline.strokeColor = (recognized ? UIColor.systemGreen : UIColor.systemYellow).cgColor
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let quad: Quad?
    let recognized: Bool

    func makeUIView(context: Context) -> PreviewUIView { PreviewUIView(session: session) }
    func updateUIView(_ view: PreviewUIView, context: Context) { view.show(quad, recognized: recognized) }
}

struct CheckView: View {
    @StateObject var model = CheckModel()
    @Environment(\.scenePhase) var phase

    var body: some View {
        ZStack {
            CameraPreview(session: model.session, quad: model.quad, recognized: model.recognition?.card != nil)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                Spacer()
                panel
            }
        }
        .onAppear { model.startCamera() }
        // Sent cards come back in the Mac's new copy, usually within a minute: check for it
        // while the app is open (the task pauses in the background).
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                model.reloadIfChanged()
            }
        }
        .onChange(of: phase) { _, p in
            // Back in the app: the Mac may have changed the collection meanwhile.
            if p == .active { model.reloadCollection() }
        }
        .fileImporter(isPresented: $model.choosingFile, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.useFile(url) }
        }
        .sheet(isPresented: $model.showingList) { ScannedListView(model: model) }
        .sheet(isPresented: $model.showingSettings) {
            NavigationStack {
                CollectionSettingsView(
                    config: model.config,
                    localDescription: "sorcery-mcp's copy of your collection in iCloud Drive (folder Sorcery). Added cards go to its Inbox; on the Mac, sorcery-mcp imports them."
                ) { model.useConfig($0) }
                .navigationTitle("Collection")
            }
        }
    }

    var topBar: some View {
        HStack {
            if model.config.kind == .web, model.hasCollection {
                Text("Live: \(model.collectionTitle)").font(.caption)
            } else if let date = model.collectionDate, model.hasCollection {
                Text("\(model.collectionTitle) of \(date.formatted(date: .abbreviated, time: .shortened))").font(.caption)
            } else {
                Text("No collection yet").font(.caption)
            }
            Spacer()
            Button("Scanned (\(model.list.total))") { model.showingList = true }.font(.caption)
            if model.config.kind == .sorceryMCP {
                Button("Folder") { model.choosingFile = true }.font(.caption)
            }
            Button { model.showingSettings = true } label: { Image(systemName: "gearshape") }.font(.caption)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    var panel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let p = model.problem {
                Text(p).font(.caption).foregroundStyle(.red)
            }
            if let r = model.recognition, r.card == nil, !r.candidates.isEmpty {
                Text("Not sure. Tap the right card:").font(.caption).foregroundStyle(.orange)
                HStack {
                    ForEach(Array(r.candidates.prefix(3).enumerated()), id: \.offset) { _, c in
                        Button(c.card) { model.pick(c.card) }.buttonStyle(.bordered).font(.caption).lineLimit(1)
                    }
                }
            }
            Toggle("✦ Scanning foils", isOn: $model.foilMode).font(.callout).tint(.purple)
            if let card = model.shownCard {
                Text(card).font(.title2.bold())
                if let s = model.status {
                    statusLines(s)
                } else if !model.hasCollection {
                    Text(model.config.kind != .sorceryMCP
                         ? "Set up the collection in Collection settings (gear)."
                         : "Tap \"Folder\" and choose iCloud Drive → Sorcery to see what you have.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Point the camera at one card on a white surface.").foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    @ViewBuilder func statusLines(_ s: CardStatus) -> some View {
        Text(s.headline).font(.headline).foregroundStyle(color(s.verdict))
        Text(s.holdings.isEmpty ? "None in your collection" : s.holdings.map { "\($0.0) \($0.1)" }.joined(separator: " · "))
            .font(.callout)
        ForEach(s.needs, id: \.list) { n in
            let missing = max(0, n.need - s.total)
            Text("\(n.list) (\(n.kind)): needs \(n.need)\(missing > 0 ? ", \(missing) missing" : ", complete")")
                .font(.callout).foregroundStyle(missing > 0 ? .orange : .secondary)
        }
        HStack {
            if let limit = s.limit { Text("Copy limit \(limit)") }
            if let p = s.price { Text(String(format: "%.2f EUR (%@)", p.eur, p.set)) }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    func color(_ v: CardStatus.Verdict) -> Color {
        switch v {
        case .needed: return .orange
        case .playset: return .green
        case .have: return .primary
        case .none: return .red
        }
    }
}

/// The scanned cards: counts, what the collection says about each, and ways to get the list out.
struct ScannedListView: View {
    @ObservedObject var model: CheckModel
    @Environment(\.dismiss) var dismiss
    @State private var confirmClear = false
    @State private var copied = false
    @State private var sending = false

    var body: some View {
        NavigationStack {
            List {
                if model.list.isEmpty {
                    Text("Cards you scan appear here.").foregroundStyle(.secondary)
                }
                // Newest first.
                ForEach(model.list.entries.reversed()) { e in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("\(e.qty)  \(e.card)")
                                if e.foil { Text("✦ Foil").font(.caption).foregroundStyle(.purple) }
                            }
                            if let s = model.status(for: e.card) {
                                Text(s.headline).font(.caption).foregroundStyle(color(s.verdict))
                            }
                        }
                        // A web service answers in a moment; ask once per card.
                        .task { if model.status(for: e.card) == nil { model.refreshStatus(e.card) } }
                        Spacer()
                        Button("−") { model.adjust(e.card, by: -1, foil: e.foil) }.buttonStyle(.borderless)
                        Button("+") { model.adjust(e.card, by: 1, foil: e.foil) }.buttonStyle(.borderless)
                    }
                    .swipeActions { Button("Delete", role: .destructive) { model.remove(e.card, foil: e.foil) } }
                    .swipeActions(edge: .leading) {
                        Button(e.foil ? "Normal" : "Foil") { model.toggleFoil(e) }.tint(.purple)
                    }
                }
            }
            .navigationTitle("Scanned: \(model.list.total)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                // Up here: four buttons don't fit in the bottom bar.
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) { confirmClear = true }.disabled(model.list.isEmpty)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    ShareLink(item: model.list.text + "\n")
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = model.list.text + "\n"
                        copied = true
                    }
                    Spacer()
                    Button("Add to collection…") { sending = true }.disabled(model.list.isEmpty)
                }
            }
            .sheet(isPresented: $sending) { SendView(model: model) }
            .confirmationDialog("Clear the scanned list?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear \(model.list.total) cards", role: .destructive) { model.clearList() }
            }
        }
    }

    func color(_ v: CardStatus.Verdict) -> Color {
        switch v {
        case .needed: return .orange
        case .playset: return .green
        case .have: return .primary
        case .none: return .red
        }
    }
}

/// Sends scanned cards to the Mac, where sorcery-mcp adds them to the chosen layer.
struct SendView: View {
    @ObservedObject var model: CheckModel
    @Environment(\.dismiss) var dismiss
    @State private var layer = "owned"
    @State private var onlyNeeded = true
    @State private var message: String?
    @State private var sendingNow = false

    var cards: [ScannedCard] {
        model.list.entries.filter { !onlyNeeded || model.isNeeded($0.card) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Layer", selection: $layer) {
                    ForEach(model.layers, id: \.self) { Text($0).tag($0) }
                }
                Section {
                    Toggle("Only cards I need", isOn: $onlyNeeded)
                } footer: {
                    Text("Cards you don't have at all, or that a deck or list still misses copies of.")
                }
                Section("\(cards.reduce(0) { $0 + $1.qty }) cards") {
                    ForEach(cards) { Text($0.line) }
                }
                Section {
                    Button(model.config.kind != .sorceryMCP ? "Add to \(model.collectionTitle)" : "Send to the Mac") {
                        sendingNow = true
                        Task {
                            message = await model.send(cards, layer: layer)
                            sendingNow = false
                        }
                    }
                    .disabled(cards.isEmpty || message != nil || sendingNow)
                } footer: {
                    Text(message ?? (model.config.kind != .sorceryMCP
                        ? "Adds them to \(layer) in \(model.collectionTitle) right away."
                        : "The Mac adds them to \(layer) while Claude or sorcery-entry is open."))
                }
            }
            .navigationTitle("Add to collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                if let first = model.layers.first, !model.layers.contains(layer) { layer = first }
                if !model.canSend {
                    message = model.config.kind != .sorceryMCP
                        ? "Set up the collection in Collection settings first."
                        : "Choose the Sorcery folder (not only the file) once, so the app may write to it."
                }
            }
        }
    }
}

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
        .onChange(of: phase) { _, p in
            // Back in the app: the Mac may have changed the collection meanwhile.
            if p == .active { model.reloadCollection() }
        }
        .fileImporter(isPresented: $model.choosingFile, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { model.useFile(url) }
        }
    }

    var topBar: some View {
        HStack {
            if let date = model.collectionDate, model.hasCollection {
                Text("Collection of \(date.formatted(date: .abbreviated, time: .shortened))").font(.caption)
            } else {
                Text("No collection yet").font(.caption)
            }
            Spacer()
            Button("Collection file") { model.choosingFile = true }.font(.caption)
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
                        Button(c.card) { model.show(c.card) }.buttonStyle(.bordered).font(.caption).lineLimit(1)
                    }
                }
            }
            if let card = model.shownCard {
                Text(card).font(.title2.bold())
                if let s = model.status {
                    statusLines(s)
                } else if !model.hasCollection {
                    Text("Choose the collection file (iCloud Drive → Sorcery → sorcery-collection.db) to see what you have.")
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

// Camera, recognition and the collection copy for the iPhone app.

import AVFoundation
import CoreImage
import SwiftUI
import UIKit

final class CheckModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var quad: Quad?
    /// The latest recognition; when unsure it carries the guesses.
    @Published var recognition: Recognition?
    /// The card on screen. It stays after the card is taken away, so the result can be read.
    @Published var shownCard: String?
    @Published var status: CardStatus?
    /// When sorcery-mcp last wrote the collection copy.
    @Published var collectionDate: Date?
    @Published var hasCollection = false
    @Published var problem: String?
    @Published var choosingFile = false
    /// Every card recognized, to share or copy as "N Name" lines.
    @Published var list = ScanList.load()
    @Published var showingList = false
    /// The Sorcery folder was chosen (not only the collection file): cards can be sent to the Mac.
    @Published var canSend = false
    @Published var layers = ["owned", "ordered", "promised"]

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "frames")
    private var recognizer: Recognizer?
    private var store: Store?
    private var busy = false
    private var lastFrame = Date.distantPast
    // A new card replaces the shown one once two frames in a row agree.
    private var streakCard: String?
    private var streak = 0
    /// When a recognized card goes on the list: as on the Mac, the same card again only after
    /// it was out of view for a moment.
    private var autoAdder = AutoAdder()

    private static let bookmarkKey = "collectionBookmark"

    /// The app's own copy of the chosen file. SQLite needs a local file; iCloud Drive files can
    /// be evicted or change underneath.
    private var localCopy: URL { dataDirectory().appendingPathComponent("collection.db") }

    override init() {
        super.init()
        do {
            recognizer = Recognizer(index: try FingerprintIndex.load())
        } catch {
            problem = "\(error)"
        }
        reloadCollection()
        #if DEBUG
        // For screenshots in the simulator, which has no camera: -showCard "Blink"
        if let card = UserDefaults.standard.string(forKey: "showCard") { show(card) }
        if UserDefaults.standard.bool(forKey: "showList") { showingList = true }
        #endif
    }

    // MARK: - collection

    /// The folder (or, as in the first version, the collection file) picked in the Files dialog:
    /// remember it, then load it.
    func useFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
        } catch {
            problem = "Can't keep access to \(url.lastPathComponent): \(error.localizedDescription)"
            return
        }
        reloadCollection()
    }

    /// Copies the chosen file again (it changes with every change on the Mac) and opens the copy.
    /// Without network the previous copy stays in use.
    func reloadCollection() {
        defer { openLocalCopy() }
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let chosen = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            problem = "Choose the Sorcery folder again."
            return
        }
        let url = chosen
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
        canSend = url.hasDirectoryPath
        // The Sorcery folder holds the collection copy; the first version bookmarked the file itself.
        let file = canSend ? url.appendingPathComponent("sorcery-collection.db") : url
        try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        // Close the open copy before replacing the file under it.
        store = nil
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &coordinationError) { readable in
            do {
                try FileManager.default.createDirectory(at: dataDirectory(), withIntermediateDirectories: true)
                let tmp = localCopy.appendingPathExtension("tmp")
                try? FileManager.default.removeItem(at: tmp)
                try FileManager.default.copyItem(at: readable, to: tmp)
                if FileManager.default.fileExists(atPath: localCopy.path) {
                    _ = try FileManager.default.replaceItemAt(localCopy, withItemAt: tmp)
                } else {
                    try FileManager.default.moveItem(at: tmp, to: localCopy)
                }
            } catch {
                copyError = error
            }
        }
        if let e = coordinationError ?? copyError {
            problem = "Collection not updated, showing the last copy: \(e.localizedDescription)"
        } else {
            problem = nil
        }
    }

    private func openLocalCopy() {
        store = nil
        hasCollection = false
        guard FileManager.default.fileExists(atPath: localCopy.path) else { return }
        do {
            let store = try Store(path: localCopy, readOnly: true)
            self.store = store
            hasCollection = true
            layers = (try? store.layers()) ?? layers
            collectionDate = (try? localCopy.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        } catch {
            problem = "The collection file can't be read: \(error)"
        }
        if let card = shownCard { show(card) }
    }

    /// Puts a card on screen with its status.
    func show(_ card: String) {
        shownCard = card
        status = try? store?.status(card)
    }

    /// A guess tapped when the scanner was unsure: that's the card.
    func pick(_ card: String) {
        autoAdder.added(card)
        addToList(card)
        show(card)
    }

    func status(for card: String) -> CardStatus? {
        try? store?.status(card)
    }

    private func addToList(_ card: String) {
        list.change(card, by: 1)
        list.save()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func adjust(_ card: String, by delta: Int) {
        list.change(card, by: delta)
        list.save()
    }

    func remove(_ card: String) {
        list.remove(card)
        list.save()
    }

    func clearList() {
        list = ScanList()
        list.save()
    }

    /// Cards the collection doesn't have, or that a deck or list still misses copies of.
    func isNeeded(_ card: String) -> Bool {
        guard let s = status(for: card) else { return true }
        switch s.verdict {
        case .none, .needed: return true
        case .have, .playset: return false
        }
    }

    /// Writes the cards to Sorcery/Inbox for sorcery-mcp's import_phone_scans, then takes them off
    /// the list. Returns a message for the screen.
    func send(_ cards: [ScannedCard], layer: String) -> String {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return "Choose the Sorcery folder first." }
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              folder.hasDirectoryPath
        else { return "Choose the Sorcery folder (not only the file) once, so the app may write to it." }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }

        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let file = folder.appendingPathComponent("Inbox").appendingPathComponent("phone-\(stamp).txt")
        var text = "// Sorcery Check, \(Date().formatted())\n// layer: \(layer)\n"
        text += cards.map { "\($0.qty) \($0.card)" }.joined(separator: "\n") + "\n"
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { target in
            do {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: target, atomically: true, encoding: .utf8)
            } catch {
                writeError = error
            }
        }
        if let e = coordinationError ?? writeError { return "Not sent: \(e.localizedDescription)" }
        for c in cards { list.remove(c.card) }
        list.save()
        let total = cards.reduce(0) { $0 + $1.qty }
        return "Sent \(total) cards for \(layer). On the Mac, ask Claude to import your phone scans."
    }

    // MARK: - camera

    func startCamera() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                DispatchQueue.main.async { self.problem = "No camera access. Allow it in Settings → Sorcery Check." }
                return
            }
            self.queue.async { self.configure() }
        }
    }

    private func configure() {
        guard session.inputs.isEmpty,
              let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device)
        else { return }
        session.beginConfiguration()
        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        session.startRunning()
    }

    // Runs on `queue`. Late frames are dropped while one is being recognized.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !busy, Date().timeIntervalSince(lastFrame) > 0.15,
              let recognizer, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        busy = true
        lastFrame = Date()
        defer { busy = false }
        // The frame is landscape while the phone is upright; recognition tries both ways round.
        guard let r = try? recognizer.recognize(CIImage(cvPixelBuffer: buffer)) else { return }
        DispatchQueue.main.async { self.handle(r) }
    }

    private func handle(_ r: Recognition) {
        // Every frame counts for the list rule, frames without a card too.
        let toAdd = autoAdder.observe(card: r.card, cardInView: r.quad != nil, at: Date())
        quad = r.quad
        guard r.quad != nil || r.card != nil else { return }
        recognition = r
        if let card = toAdd {
            addToList(card)
            show(card)
            return
        }
        guard let card = r.card else { return }
        if card == streakCard { streak += 1 } else { streakCard = card; streak = 1 }
        if streak >= 2 && card != shownCard { show(card) }
    }
}

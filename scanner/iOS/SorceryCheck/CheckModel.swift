// Camera, recognition and the collection copy for the iPhone app.

import AVFoundation
import CoreImage
import SwiftUI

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

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "frames")
    private var recognizer: Recognizer?
    private var store: Store?
    private var busy = false
    private var lastFrame = Date.distantPast
    // A new card replaces the shown one once two frames in a row agree.
    private var streakCard: String?
    private var streak = 0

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
        #endif
    }

    // MARK: - collection

    /// The file picked in the Files dialog: remember it, then load it.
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
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            problem = "Choose the collection file again."
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
        }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        // Close the open copy before replacing the file under it.
        store = nil
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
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
            store = try Store(path: localCopy, readOnly: true)
            hasCollection = true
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
        quad = r.quad
        guard r.quad != nil || r.card != nil else { return }
        recognition = r
        guard let card = r.card else { return }
        if card == streakCard { streak += 1 } else { streakCard = card; streak = 1 }
        if streak >= 2 && card != shownCard { show(card) }
    }
}

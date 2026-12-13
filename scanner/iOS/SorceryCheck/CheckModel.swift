// Camera, recognition and the collection for the iPhone app. The collection is either
// sorcery-mcp's copy in iCloud Drive (cards are sent to its Inbox) or a web service, as chosen
// in Collection settings.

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
    /// What the collection says per card, filled as answers arrive (a web service takes a moment).
    @Published var statuses: [String: CardStatus] = [:]
    /// When sorcery-mcp last wrote the collection copy; nil for a web service.
    @Published var collectionDate: Date?
    @Published var hasCollection = false
    @Published var problem: String?
    @Published var choosingFile = false
    /// Every card recognized, to share or copy as "N Name" lines.
    @Published var list = ScanList.load()
    @Published var showingList = false
    @Published var showingSettings = false
    /// New scans are foil copies; the camera can't tell foil from normal.
    @Published var foilMode = false
    @Published var config = CollectionConfig.load()
    /// Cards can be added: a web service, or the Sorcery folder (not only the file) was chosen.
    @Published var canSend = false
    @Published var layers = ["owned", "ordered", "promised"]

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "frames")
    private var recognizer: Recognizer?
    private var collection: CardCollection?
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

    var collectionTitle: String { collection?.title ?? "none" }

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

    func useConfig(_ config: CollectionConfig) {
        self.config = config
        config.save()
        reloadCollection()
    }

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

    /// Sets up the chosen collection again, e.g. when the app comes back to the screen: the Mac
    /// may have changed the collection meanwhile.
    func reloadCollection() {
        problem = nil
        switch config.kind {
        case .web, .sorceryDB:
            collection = config.remoteCollection()
            hasCollection = collection != nil
            canSend = collection != nil
            collectionDate = collection?.asOf
            if collection == nil { problem = "Set the URL in Collection settings (gear)." }
            refreshRemote()
        case .sorceryMCP:
            copyChosenFile()
            openLocalCopy()
        }
        loadLayers()
        // Ask again for every card on screen or in the list, instead of emptying `statuses`:
        // the list asked once and wouldn't ask again. sorcery-db asks after its download.
        if collection == nil {
            statuses = [:]
            status = nil
        } else if config.kind == .sorceryMCP {
            refreshKnownCards()
        }
    }

    /// sorcery-mcp: copies the collection again if the Mac wrote a newer one, e.g. after it
    /// imported the cards sent from here.
    func reloadIfChanged() {
        guard config.kind == .sorceryMCP, let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = url.hasDirectoryPath ? url.appendingPathComponent("sorcery-collection.db") : url
        // iCloud only fetches a newer version when asked.
        try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        guard let changed = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              changed > (collectionDate ?? .distantPast)
        else { return }
        reloadCollection()
    }

    private func refreshKnownCards() {
        var cards = Set(statuses.keys).union(list.entries.map(\.card))
        if let card = shownCard { cards.insert(card) }
        for card in cards { refreshStatus(card) }
    }

    /// Copies the chosen file again (it changes with every change on the Mac). Without network the
    /// previous copy stays in use.
    private func copyChosenFile() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            problem = "Choose the Sorcery folder again."
            return
        }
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
        collection = nil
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
        }
    }

    private func openLocalCopy() {
        collection = nil
        hasCollection = false
        guard FileManager.default.fileExists(atPath: localCopy.path) else { return }
        do {
            let store = try Store(path: localCopy, readOnly: true)
            collection = PhoneCopyCollection(store: store) { [weak self] cards, layer in
                guard let self else { throw StoreError(description: "app closed") }
                return try self.writeToInbox(cards, layer: layer)
            }
            hasCollection = true
            collectionDate = (try? localCopy.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            readInbox()
        } catch {
            problem = "The collection file can't be read: \(error)"
        }
    }

    /// The lists waiting in the Inbox count as part of the collection (sorcery-mcp only).
    private func readInbox() {
        guard let phone = collection as? PhoneCopyCollection,
              let data = UserDefaults.standard.data(forKey: Self.bookmarkKey)
        else { return }
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              folder.hasDirectoryPath
        else { return }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let imported = (try? phone.store.importedInboxFiles()) ?? []
        phone.waiting = Inbox.waitingCards(inbox: folder.appendingPathComponent("Inbox"), imported: imported)
    }

    /// sorcery-db: download the export again; the statuses follow. Offline the last one stays.
    private func refreshRemote() {
        guard let collection else { return }
        Task { @MainActor in
            do {
                try await collection.refresh()
            } catch {
                problem = "\(error)" + (collection.asOf != nil ? " Showing the last copy." : "")
            }
            collectionDate = collection.asOf
            refreshKnownCards()
        }
    }

    private func loadLayers() {
        guard let collection else { return }
        Task { @MainActor in
            if let found = try? await collection.layers(), !found.isEmpty { layers = found }
        }
    }

    /// Asks the collection about a card; the answer lands in `statuses`.
    func refreshStatus(_ card: String) {
        guard let collection else { return }
        Task { @MainActor in
            do {
                let s = try await collection.status(card)
                statuses[card] = s
                if card == shownCard { status = s }
            } catch {
                problem = "\(error)"
            }
        }
    }

    /// Puts a card on screen with its status.
    func show(_ card: String) {
        shownCard = card
        status = statuses[card]
        refreshStatus(card)
    }

    /// A guess tapped when the scanner was unsure: that's the card.
    func pick(_ card: String) {
        autoAdder.added(card)
        addToList(card)
        show(card)
    }

    func status(for card: String) -> CardStatus? {
        statuses[card]
    }

    private func addToList(_ card: String) {
        list.change(card, by: 1, foil: foilMode)
        list.save()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func adjust(_ card: String, by delta: Int, foil: Bool = false) {
        list.change(card, by: delta, foil: foil)
        list.save()
    }

    func remove(_ card: String, foil: Bool = false) {
        list.remove(card, foil: foil)
        list.save()
    }

    /// The whole line switches between normal and foil.
    func toggleFoil(_ entry: ScannedCard) {
        list.switchFinish(entry.card, from: entry.foil)
        list.save()
    }

    func clearList() {
        list = ScanList()
        list.save()
    }

    /// Cards the collection doesn't have, or that a deck or list still misses copies of. Unknown
    /// status counts as needed.
    func isNeeded(_ card: String) -> Bool {
        guard let s = status(for: card) else { return true }
        switch s.verdict {
        case .none, .needed: return true
        case .have, .playset: return false
        }
    }

    /// Adds the cards to the collection, then takes them off the list. Returns a message.
    @MainActor
    func send(_ cards: [ScannedCard], layer: String) async -> String {
        guard let collection else { return "No collection set up." }
        do {
            let message = try await collection.add(cards, layer: layer)
            for c in cards { list.remove(c.card, foil: c.foil) }
            list.save()
            readInbox()
            for c in cards { refreshStatus(c.card) }
            return message
        } catch {
            return "Not added: \(error)"
        }
    }

    /// sorcery-mcp can't be written from the phone: the cards go to Sorcery/Inbox, and Claude's
    /// sorcery-mcp or sorcery-entry imports them on the Mac.
    private func writeToInbox(_ cards: [ScannedCard], layer: String) throws -> String {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            throw StoreError(description: "Choose the Sorcery folder first.")
        }
        var stale = false
        guard let folder = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              folder.hasDirectoryPath
        else { throw StoreError(description: "Choose the Sorcery folder (not only the file) once, so the app may write to it.") }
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
        if let e = coordinationError ?? writeError { throw e }
        let total = cards.reduce(0) { $0 + $1.qty }
        return "Sent \(total) cards for \(layer). The Mac imports them while Claude or sorcery-entry is open; they show here about a minute later."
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

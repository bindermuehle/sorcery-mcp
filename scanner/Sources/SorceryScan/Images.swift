// Reference images from the public Google Drive folder linked on api.sorcerytcg.com.
// Sorcery's own image CDN must not be used. One image per artwork: a foil printing is skipped
// when the standard printing of the same set and product exists, because the art is the same.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let driveFolder = "17IrJkRGmIU9fDSTU2JQEU9JlFzb5liLJ"

func imageDirectory() -> URL {
    dataDirectory().appendingPathComponent("images")
}

/// Slugs come from the card API and become file names: only letters, digits, "_" and "-", so a
/// slug like "../x" can't write outside the images folder.
func isSafeSlug(_ slug: String) -> Bool {
    !slug.isEmpty && slug.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
}

func imageURL(_ slug: String) -> URL {
    precondition(isSafeSlug(slug), "unsafe slug \(slug)")
    return imageDirectory().appendingPathComponent("\(slug).jpg")
}

/// File name without extension -> Drive file id, from the folder's public embedded view.
func driveIndex() async throws -> [String: String] {
    let url = URL(string: "https://drive.google.com/embeddedfolderview?id=\(driveFolder)")!
    let (data, response) = try await URLSession.shared.data(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200, let html = String(data: data, encoding: .utf8) else {
        throw StoreError(description: "Google Drive folder listing failed")
    }
    let pattern = #"href="https://drive\.google\.com/file/d/([^/"?]+)[^"]*"[^>]*>[\s\S]*?<div class="flip-entry-title">([^<]+)</div>"#
    let regex = try NSRegularExpression(pattern: pattern)
    var index: [String: String] = [:]
    for m in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
        guard let id = Range(m.range(at: 1), in: html), let name = Range(m.range(at: 2), in: html) else { continue }
        let file = String(html[name])
        let slug = (file as NSString).deletingPathExtension
        index[slug] = String(html[id])
    }
    if index.isEmpty { throw StoreError(description: "no images found in the Google Drive folder") }
    return index
}

/// All printings from the official card API. The slug is also the image's file name in the
/// Drive folder. Saved next to the images, for `index`.
func apiPrintings() async throws -> [Printing] {
    let (data, response) = try await URLSession.shared.data(from: URL(string: "https://api.sorcerytcg.com/api/cards")!)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
          let cards = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { throw StoreError(description: "card API did not return a card list") }
    var out: [Printing] = []
    for card in cards {
        guard let name = card["name"] as? String else { continue }
        for p in card["printings"] as? [[String: Any]] ?? [] {
            guard let slug = p["slug"] as? String, isSafeSlug(slug) else { continue }
            let meta = p["meta"] as? [String: Any] ?? [:]
            out.append(Printing(
                slug: slug, card: name,
                set: (p["set"] as? [String: Any])?["name"] as? String ?? "",
                finish: meta["finish"] as? String ?? "",
                product: meta["product"] as? String ?? ""
            ))
        }
    }
    return out
}

var printingsURL: URL { dataDirectory().appendingPathComponent("printings.tsv") }

func savePrintings(_ printings: [Printing]) throws {
    let lines = printings.map { [$0.slug, $0.card, $0.set, $0.finish, $0.product].joined(separator: "\t") }
    try (lines.joined(separator: "\n") + "\n").write(to: printingsURL, atomically: true, encoding: .utf8)
}

func loadPrintings() throws -> [Printing] {
    guard let text = try? String(contentsOf: printingsURL, encoding: .utf8) else {
        throw StoreError(description: "no card list yet. Run: sorcery-scan fetch")
    }
    return text.split(separator: "\n").compactMap { line in
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        return f.count == 5 && isSafeSlug(f[0]) ? Printing(slug: f[0], card: f[1], set: f[2], finish: f[3], product: f[4]) : nil
    }
}

/// The printings whose images are fingerprinted: every artwork once.
func referencePrintings(_ all: [Printing]) -> [Printing] {
    let slugs = Set(all.map(\.slug))
    return all.filter { p in
        // "001-abundance-b-f" -> "001-abundance-b-s"
        guard p.finish == "Foil", p.slug.hasSuffix("-f") else { return true }
        return !slugs.contains(String(p.slug.dropLast()) + "s")
    }
}

/// Saves image data as a JPEG at most 531 pixels on the long side, the size of the older sets'
/// images. The fingerprint model works at a lower resolution, so larger images only cost disk.
func saveJPEG(_ data: Data, to url: URL) throws {
    let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: 531,
        kCGImageSourceCreateThumbnailWithTransform: true,
    ] as CFDictionary
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw StoreError(description: "not an image") }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw StoreError(description: "cannot write \(url.path)") }
}

struct FetchResult {
    var downloaded = 0
    var present = 0
    /// Printings the Drive folder has no image for.
    var noImage: [String] = []
    var failed: [String] = []
}

/// Downloads missing reference images.
func fetchImages(log: @escaping (String) -> Void) async throws -> FetchResult {
    try FileManager.default.createDirectory(at: imageDirectory(), withIntermediateDirectories: true)
    let all = try await apiPrintings()
    try savePrintings(all)
    let wanted = referencePrintings(all)
    let index = try await driveIndex()
    var result = FetchResult()
    result.noImage = wanted.filter { index[$0.slug] == nil }.map(\.slug)
    let missing = wanted.filter { index[$0.slug] != nil && !FileManager.default.fileExists(atPath: imageURL($0.slug).path) }
    result.present = wanted.count - missing.count - result.noImage.count
    log("\(wanted.count) artworks, \(result.present) already downloaded, \(missing.count) to fetch, \(result.noImage.count) without image")
    // A few downloads at a time: fast enough, and gentle on Google Drive.
    try await withThrowingTaskGroup(of: (String, Bool).self) { group in
        var queue = missing.makeIterator()
        func next() -> Bool {
            guard let p = queue.next() else { return false }
            group.addTask {
                guard let id = index[p.slug] else { return (p.slug, false) }
                let url = URL(string: "https://drive.google.com/uc?export=download&id=\(id)")!
                for attempt in 0..<3 {
                    do {
                        let (data, response) = try await URLSession.shared.data(from: url)
                        let type = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
                        if type.hasPrefix("image/") {
                            try saveJPEG(data, to: imageURL(p.slug))
                            return (p.slug, true)
                        }
                    } catch {}
                    try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000)
                }
                return (p.slug, false)
            }
            return true
        }
        for _ in 0..<6 { _ = next() }
        while let (slug, ok) = try await group.next() {
            if ok { result.downloaded += 1 } else { result.failed.append(slug) }
            let n = result.downloaded + result.failed.count
            if n % 100 == 0 { log("\(n) of \(missing.count)") }
            _ = next()
        }
    }
    return result
}

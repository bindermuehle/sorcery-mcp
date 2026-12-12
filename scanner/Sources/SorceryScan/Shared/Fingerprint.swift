// Image fingerprints with Vision's feature print: a vector per image; similar images have a
// small Euclidean distance between their vectors. The index holds one vector per artwork.

import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Vectors from different model revisions can't be compared, and the default revision depends on
/// the macOS version. Revision 2 exists on every macOS the scanner supports (14 and later), so
/// the index shipped with the app works everywhere.
let featurePrintRevision = VNGenerateImageFeaturePrintRequestRevision2

func featurePrint(_ image: CGImage) throws -> [Float] {
    let request = VNGenerateImageFeaturePrintRequest()
    request.revision = featurePrintRevision
    // Cards have a fixed shape: stretching to the model's input keeps every part of the card.
    request.imageCropAndScaleOption = .scaleFill
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    guard let obs = request.results?.first else { throw StoreError(description: "no feature print") }
    let data = obs.data
    switch obs.elementType {
    case .float:
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    case .double:
        return data.withUnsafeBytes { $0.bindMemory(to: Double.self).map { Float($0) } }
    default:
        throw StoreError(description: "unknown feature print element type")
    }
}

func loadImage(_ url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

struct IndexMeta: Codable {
    var revision: Int?
    var dim: Int
    var slugs: [String]
    var cards: [String]
}

struct FingerprintIndex {
    let meta: IndexMeta
    /// Row-major, one row of `meta.dim` floats per slug.
    let vectors: [Float]

    static var metaURL: URL { dataDirectory().appendingPathComponent("fingerprints.json") }
    static var vectorsURL: URL { dataDirectory().appendingPathComponent("fingerprints.bin") }

    var count: Int { meta.slugs.count }

    /// The index built on this Mac (`sorcery-scan index`) if there is one, else the one shipped
    /// in the app bundle.
    static func load() throws -> FingerprintIndex {
        var places = [(metaURL, vectorsURL)]
        if let m = Bundle.main.url(forResource: "fingerprints", withExtension: "json"),
           let v = Bundle.main.url(forResource: "fingerprints", withExtension: "bin") {
            places.append((m, v))
        }
        for (m, v) in places {
            guard let metaData = try? Data(contentsOf: m), let vecData = try? Data(contentsOf: v) else { continue }
            let meta = try JSONDecoder().decode(IndexMeta.self, from: metaData)
            guard meta.revision == featurePrintRevision else {
                throw StoreError(description: "\(m.path) was built with another fingerprint model; run sorcery-scan index again")
            }
            let vectors = vecData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            guard vectors.count == meta.dim * meta.slugs.count else {
                throw StoreError(description: "\(v.path) is damaged; run sorcery-scan index again")
            }
            return FingerprintIndex(meta: meta, vectors: vectors)
        }
        throw StoreError(description: "no fingerprint index. Run: sorcery-scan fetch, then sorcery-scan index")
    }

    func save(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(meta).write(to: dir.appendingPathComponent("fingerprints.json"))
        try vectors.withUnsafeBytes { try Data($0).write(to: dir.appendingPathComponent("fingerprints.bin")) }
    }

    /// Fingerprints every downloaded reference image.
    static func build(log: (String) -> Void) throws -> FingerprintIndex {
        let refs = referencePrintings(try CardDatabase.load().allPrintings).filter {
            FileManager.default.fileExists(atPath: imageURL($0.slug).path)
        }
        if refs.isEmpty { throw StoreError(description: "no reference images. Run: sorcery-scan fetch") }
        var meta = IndexMeta(revision: featurePrintRevision, dim: 0, slugs: [], cards: [])
        var vectors: [Float] = []
        for (i, p) in refs.enumerated() {
            guard let image = loadImage(imageURL(p.slug)) else { continue }
            let v = try featurePrint(image)
            if meta.dim == 0 { meta.dim = v.count }
            guard v.count == meta.dim else { continue }
            meta.slugs.append(p.slug)
            meta.cards.append(p.card)
            vectors += v
            if (i + 1) % 200 == 0 { log("\(i + 1) of \(refs.count)") }
        }
        let index = FingerprintIndex(meta: meta, vectors: vectors)
        try index.save(to: dataDirectory())
        return index
    }

    /// The `k` closest rows: (row, distance), closest first.
    func nearest(_ q: [Float], k: Int) -> [(Int, Float)] {
        guard q.count == meta.dim else { return [] }
        var dists = [Float](repeating: 0, count: count)
        vectors.withUnsafeBufferPointer { all in
            q.withUnsafeBufferPointer { qp in
                for i in 0..<count {
                    var d: Float = 0
                    vDSP_distancesq(all.baseAddress! + i * meta.dim, 1, qp.baseAddress!, 1, &d, vDSP_Length(meta.dim))
                    dists[i] = d.squareRoot()
                }
            }
        }
        return dists.enumerated().sorted { $0.element < $1.element }.prefix(k).map { ($0.offset, $0.element) }
    }
}

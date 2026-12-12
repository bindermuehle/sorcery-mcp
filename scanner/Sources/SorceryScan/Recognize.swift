// From a camera frame or photo to a card: find the card (Vision rectangle detection), flatten it
// (Core Image perspective correction), fingerprint it, and check the name with text recognition
// when the fingerprint alone is not clear.

import CoreImage
import Foundation
import Vision

/// Card corners in normalized image coordinates (origin bottom-left, as Vision reports them).
struct Quad {
    let topLeft, topRight, bottomRight, bottomLeft: CGPoint
}

struct Candidate {
    let card: String
    let slug: String
    let distance: Float
}

struct Recognition {
    /// nil when no card shape was found and the whole image was used.
    let quad: Quad?
    /// Best match first, one entry per card.
    let candidates: [Candidate]
    /// The card the decision rules picked; nil when unsure.
    let card: String?
    let ocrConfirmed: Bool
    let ocrLines: [String]
    /// The flattened card in the orientation that matched best.
    let crop: CGImage?

    var best: Candidate? { candidates.first }
    /// Distance gap to the best different card; large is good.
    var margin: Float {
        guard candidates.count > 1 else { return .infinity }
        return candidates[1].distance - candidates[0].distance
    }
}

/// Decision thresholds for the fingerprint alone, calibrated with `sorcery-scan selftest`
/// (2000 synthetic photos, 5 seeds, full index): wrong best matches had a gap of at most 0.091
/// to the next card. 0.12 leaves room for real photos, which are noisier. Below these, the
/// title on the card decides.
struct Thresholds {
    var maxDistance: Float = 0.9
    var minMargin: Float = 0.12
}

// MARK: - names

/// Lowercase ASCII letters and digits; accents stripped, as text::normalize in Rust.
func normalizeName(_ s: String) -> String {
    let folded = s
        .replacingOccurrences(of: "&", with: "and")
        .replacingOccurrences(of: "ß", with: "ss")
        .replacingOccurrences(of: "æ", with: "ae").replacingOccurrences(of: "Æ", with: "ae")
        .replacingOccurrences(of: "œ", with: "oe").replacingOccurrences(of: "ø", with: "o")
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
    return String(folded.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.map(Character.init)).lowercased()
}

/// Edit distance where swapping two adjacent letters counts as one edit.
func editDistance(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var before = [Int](repeating: 0, count: b.count + 1)
    var prev = Array(0...b.count)
    for i in 1...a.count {
        var cur = [Int](repeating: i, count: b.count + 1)
        for j in 1...b.count {
            var d = min(prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1), prev[j] + 1, cur[j - 1] + 1)
            if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d = min(d, before[j - 2] + 1) }
            cur[j] = d
        }
        before = prev
        prev = cur
    }
    return prev[b.count]
}

/// Is this line of text the card's title? The line must start with the name's words, with a
/// few OCR errors allowed, none for names under 5 letters ("Bog" must not match
/// "Boneyard"). One short leading word is skipped: the mana cost is sometimes read as text.
func titleMatches(_ line: String, name: String) -> Bool {
    titleErrors(line, name: name) != nil
}

/// OCR errors needed to read `line` as starting with `name`; nil if it doesn't.
func titleErrors(_ line: String, name: String) -> Int? {
    let n = normalizeName(name)
    guard n.count >= 3 else { return nil }
    var best: Int?
    let allowed = n.count >= 5 ? max(1, n.count / 6) : 0
    var words = line.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "—" || $0 == "–" })
        .map { normalizeName(String($0)) }.filter { !$0.isEmpty }
    for skip in 0...1 {
        if skip == 1 {
            guard let first = words.first, first.count <= 2 else { break }
            words.removeFirst()
        }
        var joined = ""
        for w in words {
            joined += w
            if joined.count + allowed < n.count { continue }
            let d = editDistance(joined, n)
            if d <= allowed { best = min(best ?? d, d) }
            if joined.count > n.count + allowed { break }
        }
    }
    return best
}

/// A line of recognized text and its box in normalized coordinates (origin bottom-left).
struct TextLine {
    let text: String
    let box: CGRect
}

/// The lines in the title's font. Vision reads text in any orientation, so position on the card
/// says nothing; the title is the largest text. Size is the shorter side of the line's box in
/// pixels, which works for horizontal and vertical lines.
func titleLines(_ lines: [TextLine], width: CGFloat, height: CGFloat) -> [String] {
    let sized = lines.filter { normalizeName($0.text).count >= 3 }.map { l in
        (l.text, min(l.box.width * width, l.box.height * height))
    }
    guard let biggest = sized.map(\.1).max() else { return [] }
    return sized.filter { $0.1 >= biggest * 0.75 }.map(\.0)
}

// MARK: - image steps

let ciContext = CIContext(options: [.useSoftwareRenderer: false])

/// Possible card outlines, most likely first: the most card-shaped rectangles from edge
/// detection, then the document segmentation network's outline. Edge detection misses dark
/// cards on dark surfaces or picks an inner box (art, text); the caller keeps whichever outline
/// fingerprints best.
func detectQuads(_ image: CIImage, max count: Int = 3) -> [Quad] {
    let request = VNDetectRectanglesRequest()
    // Sorcery cards are 63 x 88 mm: ratio 0.72, whichever way they lie.
    request.minimumAspectRatio = 0.6
    request.maximumAspectRatio = 0.82
    request.minimumSize = 0.2
    request.quadratureTolerance = 25
    request.minimumConfidence = 0.3
    request.maximumObservations = 8
    let doc = VNDetectDocumentSegmentationRequest()
    try? VNImageRequestHandler(ciImage: image, options: [:]).perform([request, doc])
    // Shape is measured in pixels, since normalized coordinates are stretched.
    let w = image.extent.width, h = image.extent.height
    func len(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot((a.x - b.x) * w, (a.y - b.y) * h) }
    func quad(_ r: VNRectangleObservation) -> Quad {
        Quad(topLeft: r.topLeft, topRight: r.topRight, bottomRight: r.bottomRight, bottomLeft: r.bottomLeft)
    }
    let scored = (request.results ?? []).map { r -> (Quad, CGFloat) in
        let side1 = (len(r.topLeft, r.topRight) + len(r.bottomLeft, r.bottomRight)) / 2
        let side2 = (len(r.topLeft, r.bottomLeft) + len(r.topRight, r.bottomRight)) / 2
        let ratio = min(side1, side2) / max(side1, side2)
        let area = side1 * side2 / (w * h)
        // Card shape matters most; among similar shapes prefer the bigger rectangle.
        return (quad(r), abs(ratio - 0.716) - area * 0.2)
    }
    var quads = scored.sorted { $0.1 < $1.1 }.prefix(count).map(\.0)
    if let d = doc.results?.first, d.confidence >= 0.5 { quads.append(quad(d)) }
    return quads
}

/// The flattened card, portrait, in both orientations it could have (upright and upside down,
/// or turned either way for a card lying sideways). Trying all four orientations was worse in
/// the self-test: more chances for a wrong card to match by accident.
func cardCrops(_ image: CIImage, quad: Quad?) -> [CGImage] {
    var flat = image
    if let q = quad {
        let size = image.extent.size
        let px = { (p: CGPoint) in CIVector(x: p.x * size.width + image.extent.minX, y: p.y * size.height + image.extent.minY) }
        flat = image.applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": px(q.topLeft), "inputTopRight": px(q.topRight),
            "inputBottomRight": px(q.bottomRight), "inputBottomLeft": px(q.bottomLeft),
        ])
    }
    let landscape = flat.extent.width > flat.extent.height
    let orientations: [CGImagePropertyOrientation] = landscape ? [.right, .left] : [.up, .down]
    return orientations.compactMap { o in
        let oriented = flat.oriented(o)
        // About the size of the reference images; the fingerprint model scales anyway.
        let scale = 531 / oriented.extent.height
        let scaled = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ciContext.createCGImage(scaled, from: scaled.extent)
    }
}

func recognizeText(_ image: CGImage) -> [TextLine] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    // Card names are made-up words; spelling correction would "fix" them.
    request.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    return (request.results ?? []).compactMap { o in
        o.topCandidates(1).first.map { TextLine(text: $0.string, box: o.boundingBox) }
    }
}

func rotated(_ image: CGImage, _ o: CGImagePropertyOrientation) -> CGImage? {
    let ci = CIImage(cgImage: image).oriented(o)
    return ciContext.createCGImage(ci, from: ci.extent)
}

// MARK: - recognizer

final class Recognizer {
    let index: FingerprintIndex
    var thresholds = Thresholds()
    /// normalizeName(card) -> card, for names read from the card. Short names are left out:
    /// a short line of rules text could match them by chance.
    private let byName: [String: String]

    init(index: FingerprintIndex) {
        self.index = index
        var byName: [String: String] = [:]
        for card in Set(index.meta.cards) {
            let n = normalizeName(card)
            if n.count >= 6 { byName[n] = card }
        }
        self.byName = byName
    }

    /// Best candidates for one flattened card image, one per card.
    func candidates(_ crop: CGImage) throws -> [Candidate] {
        var seen = Set<String>()
        var out: [Candidate] = []
        for (row, d) in index.nearest(try featurePrint(crop), k: 40) {
            let card = index.meta.cards[row]
            if seen.insert(card).inserted {
                out.append(Candidate(card: card, slug: index.meta.slugs[row], distance: d))
            }
        }
        return out
    }

    /// - Parameter useText: run text recognition when the fingerprint is unclear (slower).
    func recognize(_ image: CIImage, useText: Bool = true) throws -> Recognition {
        let quads = detectQuads(image)
        // No outline found: the card may fill the frame.
        let tries: [Quad?] = quads.isEmpty ? [nil] : quads
        var best: ([Candidate], CGImage, Quad?)?
        for q in tries {
            for crop in cardCrops(image, quad: q) {
                let c = try candidates(crop)
                if let d = c.first?.distance, d < (best?.0.first?.distance ?? .infinity) { best = (c, crop, q) }
            }
        }
        guard let (cands, crop, quad) = best, let top = cands.first else {
            return Recognition(quad: nil, candidates: [], card: nil, ocrConfirmed: false, ocrLines: [], crop: nil)
        }
        let margin = cands.count > 1 ? cands[1].distance - top.distance : .infinity
        if top.distance <= thresholds.maxDistance && margin >= thresholds.minMargin {
            return Recognition(quad: quad, candidates: cands, card: top.card, ocrConfirmed: false, ocrLines: [], crop: crop)
        }
        guard useText else {
            return Recognition(quad: quad, candidates: cands, card: nil, ocrConfirmed: false, ocrLines: [], crop: crop)
        }
        // Unclear: read the title and take the closest candidate whose name it is. Only the title
        // counts, because rules text names other cards ("Summon a Skeleton").
        let read = recognizeText(crop)
        let titles = titleLines(read, width: CGFloat(crop.width), height: CGFloat(crop.height))
        let shortlist = Array(cands.prefix(8))
        // Several can match: "Mountain Pass" is two errors from "Mountain Peaks", and "Skeleton"
        // starts "Skeleton Army". Fewest errors wins, then the longest name.
        let scored = shortlist.compactMap { c -> (String, Int, Int)? in
            let errors = titles.compactMap { titleErrors($0, name: c.card) }.min()
            return errors.map { (c.card, $0, normalizeName(c.card).count) }
        }
        var card = scored.min { ($0.1, -$0.2) < ($1.1, -$1.2) }?.0
        if card == nil {
            // The fingerprint missed it: accept a title that is exactly a card name.
            card = titles.lazy.compactMap { self.byName[normalizeName($0)] }.first
        }
        let lines = read.map(\.text)
        return Recognition(quad: quad, candidates: cands, card: card, ocrConfirmed: card != nil, ocrLines: lines, crop: crop)
    }
}

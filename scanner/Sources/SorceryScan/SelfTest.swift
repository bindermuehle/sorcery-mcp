// Synthetic photos made from reference images, to measure recognition and pick thresholds.
// They are easier than real photos (same artwork file as the reference, no print or sleeve
// differences), so real accuracy will be lower.

import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

/// A fake photo of the card: on a textured background, rotated by a multiple of 90° plus a little,
/// tilted, with changed lighting, blur, sometimes glare, and JPEG compression.
func syntheticPhoto(_ card: CGImage, light: Bool, rng: inout SeededRandom) -> CIImage {
    let canvas = CGRect(x: 0, y: 0, width: 1280, height: 960)
    // A plain table or mat with a little texture, light or dark.
    let level = light ? CGFloat.random(in: 0.6...0.9, using: &rng) : CGFloat.random(in: 0.08...0.25, using: &rng)
    let base = CIImage(color: CIColor(red: level, green: level * .random(in: 0.9...1.05, using: &rng), blue: level * .random(in: 0.85...1.05, using: &rng)))
    let texture = CIFilter(name: "CIRandomGenerator")!.outputImage!
        .applyingGaussianBlur(sigma: 3)
        .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputBrightness": -0.5, "inputContrast": 0.15])
    let background = texture.applyingFilter("CIAdditionCompositing", parameters: ["inputBackgroundImage": base]).cropped(to: canvas)

    var img = CIImage(cgImage: card)
    let quarter = Int.random(in: 0..<4, using: &rng)
    img = img.oriented([CGImagePropertyOrientation.up, .right, .down, .left][quarter])
    // Card height 45–75% of the frame.
    let longSide = max(img.extent.width, img.extent.height)
    let scale = canvas.height * .random(in: 0.45...0.75, using: &rng) / longSide
    img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    // Tilt: the camera is not straight above the card.
    let e = img.extent
    let j = { (rng: inout SeededRandom) in CGFloat.random(in: -0.08...0.08, using: &rng) * e.height }
    img = img.applyingFilter("CIPerspectiveTransform", parameters: [
        "inputTopLeft": CIVector(x: e.minX + j(&rng), y: e.maxY + j(&rng)),
        "inputTopRight": CIVector(x: e.maxX + j(&rng), y: e.maxY + j(&rng)),
        "inputBottomRight": CIVector(x: e.maxX + j(&rng), y: e.minY + j(&rng)),
        "inputBottomLeft": CIVector(x: e.minX + j(&rng), y: e.minY + j(&rng)),
    ])
    img = img.transformed(by: CGAffineTransform(rotationAngle: .random(in: -0.15...0.15, using: &rng)))
    let dx = canvas.midX - img.extent.midX + .random(in: -120...120, using: &rng)
    let dy = canvas.midY - img.extent.midY + .random(in: -60...60, using: &rng)
    img = img.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    var photo = img.composited(over: background).cropped(to: canvas)

    photo = photo.applyingFilter("CIColorControls", parameters: [
        "inputBrightness": Double.random(in: -0.08...0.08, using: &rng),
        "inputContrast": Double.random(in: 0.85...1.15, using: &rng),
        "inputSaturation": Double.random(in: 0.75...1.2, using: &rng),
    ])
    photo = photo.applyingFilter("CITemperatureAndTint", parameters: [
        "inputNeutral": CIVector(x: .random(in: 5000...7500, using: &rng), y: 0),
    ])
    if Bool.random(using: &rng) {
        // Glare: a soft white spot somewhere on the card.
        let center = CIVector(x: img.extent.midX + .random(in: -80...80, using: &rng), y: img.extent.midY + .random(in: -100...100, using: &rng))
        let glare = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": center, "inputRadius0": 10, "inputRadius1": CGFloat.random(in: 60...150, using: &rng),
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: .random(in: 0.4...0.8, using: &rng)),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0),
        ])!.outputImage!
        photo = glare.composited(over: photo).cropped(to: canvas)
    }
    photo = photo.clampedToExtent().applyingGaussianBlur(sigma: .random(in: 0...1.6, using: &rng)).cropped(to: canvas)

    // JPEG round trip, like a camera frame.
    let data = NSMutableData()
    if let cg = ciContext.createCGImage(photo, from: canvas),
       let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(dest)
        if let back = CIImage(data: data as Data) { return back }
    }
    return photo
}

func percentile(_ xs: [Float], _ p: Double) -> Float {
    guard !xs.isEmpty else { return .nan }
    let s = xs.sorted()
    return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

func selfTest(n: Int, recognizer: Recognizer, saveExamples: URL?) throws {
    var rng = SeededRandom(state: UInt64(ProcessInfo.processInfo.environment["SEED"] ?? "42") ?? 42)
    let index = recognizer.index
    var right = 0, rightByText = 0, unsure = 0, wrong = 0, noQuad = 0
    var rightOn = [0, 0], noQuadOn = [0, 0]
    var rightDist: [Float] = [], rightMargin: [Float] = [], wrongDist: [Float] = [], wrongMargin: [Float] = []
    var wrongCases: [String] = []
    let start = Date()
    for i in 0..<n {
        let row = Int.random(in: 0..<index.count, using: &rng)
        let truth = index.meta.cards[row]
        guard let card = loadImage(imageURL(index.meta.slugs[row])) else { continue }
        let light = i % 2 == 0
        let photo = syntheticPhoto(card, light: light, rng: &rng)
        if let dir = saveExamples, i < 5, let cg = ciContext.createCGImage(photo, from: photo.extent) {
            let url = dir.appendingPathComponent("synthetic-\(i).jpg")
            if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cg, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        let r = try recognizer.recognize(photo)
        if r.quad == nil { noQuad += 1; noQuadOn[light ? 0 : 1] += 1 }
        if r.card == truth { rightOn[light ? 0 : 1] += 1 }
        let fpRight = r.best?.card == truth
        if fpRight, let b = r.best {
            rightDist.append(b.distance)
            if r.margin.isFinite { rightMargin.append(r.margin) }
        } else if let b = r.best {
            wrongDist.append(b.distance)
            if r.margin.isFinite { wrongMargin.append(r.margin) }
        }
        switch r.card {
        case nil: unsure += 1
        case truth?: right += 1; if r.ocrConfirmed { rightByText += 1 }
        default:
            wrong += 1
            wrongCases.append("\(truth) -> \(r.card!) (d \(r.best?.distance ?? -1), text: \(r.ocrConfirmed))")
            if let dir = ProcessInfo.processInfo.environment["DEBUG_DIR"] {
                let base = URL(fileURLWithPath: dir).appendingPathComponent("wrong-\(i)")
                for (img, suffix) in [(ciContext.createCGImage(photo, from: photo.extent), "photo"), (r.crop, "crop")] {
                    guard let img, let dest = CGImageDestinationCreateWithURL(base.appendingPathExtension("\(suffix).jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
                    CGImageDestinationAddImage(dest, img, nil)
                    CGImageDestinationFinalize(dest)
                }
                if let crop = r.crop {
                    print("wrong-\(i): \(truth) -> \(r.card!); text in crop:")
                    for l in recognizeText(crop) { print(String(format: "   y %.2f  %@", l.box.midY, l.text)) }
                }
            }
        }
    }
    let secs = Date().timeIntervalSince(start)
    print("""
    \(n) synthetic photos, \(String(format: "%.0f", secs * 1000 / Double(n))) ms each
    right: \(right) (\(rightByText) of them decided by reading the name)
    unsure (not added): \(unsure)
    WRONG: \(wrong)
    no card shape found (whole photo used): \(noQuad)
    light background: \(rightOn[0]) right, \(noQuadOn[0]) without card shape; dark background: \(rightOn[1]) right, \(noQuadOn[1]) without card shape
    fingerprint distance when the best match is right: median \(percentile(rightDist, 0.5)), 90% \(percentile(rightDist, 0.9)), max \(percentile(rightDist, 1))
    margin to the next card when right: 10% \(percentile(rightMargin, 0.1)), median \(percentile(rightMargin, 0.5))
    distance when the best match is wrong: min \(percentile(wrongDist, 0)), median \(percentile(wrongDist, 0.5)) (\(wrongDist.count) cases)
    margin when the best match is wrong: median \(percentile(wrongMargin, 0.5)), 90% \(percentile(wrongMargin, 0.9)), max \(percentile(wrongMargin, 1))
    """)
    for w in wrongCases.prefix(10) { print("  wrong: \(w)") }
}

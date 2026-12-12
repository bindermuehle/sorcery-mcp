// sorcery-scan: recognise Sorcery cards with the camera and add them to the collection.
//   sorcery-scan fetch          download the card database and reference images (~180 MB)
//   sorcery-scan index [dir]    fingerprint the reference images; also save the index to dir
//                               (scanner/index, to ship it with the app)
//   sorcery-scan match <image>  recognise the card in a photo
//   sorcery-scan selftest [n]   accuracy on n synthetic photos made from reference images
//   sorcery-scan                open the camera window

import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

func runCommand(_ args: [String]) async -> Int32 {
    do {
        switch args.first {
        case "fetch":
            let r = try await fetchImages { print($0) }
            print("Downloaded \(r.downloaded), already there \(r.present), no image in the Drive folder \(r.noImage.count), failed \(r.failed.count)")
            if !r.failed.isEmpty { print("Failed (run fetch again to retry): \(r.failed.prefix(20).joined(separator: ", "))") }
            return r.failed.isEmpty ? 0 : 1
        case "index":
            let index = try FingerprintIndex.build { print($0) }
            if args.count > 1 {
                // Ship the card database the index was built from with it.
                let dir = URL(fileURLWithPath: args[1])
                try index.save(to: dir)
                try CardDatabase.load().save(to: dir.appendingPathComponent(CardDatabase.fileName))
            }
            print("Fingerprinted \(index.count) artworks of \(Set(index.meta.cards).count) cards (\(index.meta.dim) values each)")
            return 0
        case "match":
            guard args.count > 1, let image = CIImage(contentsOf: URL(fileURLWithPath: args[1])) else {
                print("usage: sorcery-scan match <image> [crop.jpg]")
                return 2
            }
            let recognizer = Recognizer(index: try FingerprintIndex.load())
            let r = try recognizer.recognize(image)
            print(r.quad == nil ? "No card shape found; used the whole image." : "Card found.")
            for c in r.candidates.prefix(5) {
                print(String(format: "  %.3f  %@  (%@)", c.distance, c.card, c.slug))
            }
            if !r.ocrLines.isEmpty { print("Text read: \(r.ocrLines.prefix(6).joined(separator: " | "))") }
            if args.count > 2, let crop = r.crop,
               let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, crop, nil)
                CGImageDestinationFinalize(dest)
            }
            if let card = r.card {
                print("Result: \(card)\(r.ocrConfirmed ? " (confirmed by the name on the card)" : "")")
            } else {
                print("Result: unsure")
            }
            return 0
        case "selftest":
            let n = args.count > 1 ? Int(args[1]) ?? 100 : 100
            let recognizer = Recognizer(index: try FingerprintIndex.load())
            let examples = args.count > 2 ? URL(fileURLWithPath: args[2]) : nil
            try selfTest(n: n, recognizer: recognizer, saveExamples: examples)
            return 0
        default:
            print("usage: sorcery-scan [fetch | index [dir] | match <image> [crop.jpg] | selftest [n] [example-dir]]")
            return 2
        }
    } catch {
        FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
        return 1
    }
}

// macOS adds "-psn_..." arguments when an app is opened from Finder.
let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") && !$0.hasPrefix("-NS") }
if args.isEmpty {
    ScannerApp.main()
} else {
    let done = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task.detached {
        code = await runCommand(args)
        done.signal()
    }
    done.wait()
    exit(code)
}

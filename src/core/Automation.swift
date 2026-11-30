import AppKit
import Foundation
import Vision
import Virtualization

/// One step of an automation script run inside the process that owns the VM
/// (one round trip for many actions).
struct ScriptStep: Codable {
    enum Op: String, Codable {
        case input          // InputAction (key / type / click / move / drag / scroll)
        case clickText      // find `text` on screen (OCR) and click it
        case waitText       // wait until `text` appears
        case wait           // sleep `seconds`
        case settle         // wait until the screen changes (if expected) and then stops changing
        case typeSecret     // type the guest account's "password" or "user" (from vm.yaml)
        case unlock         // wake the display; if the lock screen shows, log the guest account in
    }
    var op: Op
    var input: InputAction?
    var text: String?
    var seconds: Double?
    /// clickText: which match (0 = best).  typeSecret: unused.
    var index: Int?
    /// clickText / waitText: when the label does not appear in time, carry on
    /// with the next step instead of failing (for dialogs that may or may not
    /// be there).
    var optional: Bool?
}

/// A recognised line of text, in screenshot pixel coordinates (top-left origin).
struct OCRLine: Codable {
    var text: String
    var x: Int          // centre
    var y: Int
    var width: Int
    var height: Int
    var confidence: Float
}

enum Automation {
    /// Captures the display synchronously (call from a background thread).
    static func capture(_ session: @escaping () -> GuestDisplayView?) -> CGImage? {
        var image: CGImage?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let view = session() else { done.signal(); return }
            GuestDisplay.captureCGImage(of: view) { image = $0; done.signal() }
        }
        _ = done.wait(timeout: .now() + 10)
        return image
    }

    /// Text on screen, top to bottom.
    static func recognize(_ image: CGImage, fast: Bool = false) -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let lines: [OCRLine] = (request.results ?? []).compactMap { obs in
            guard let candidate = obs.topCandidates(1).first else { return nil }
            let box = obs.boundingBox
            return OCRLine(text: candidate.string,
                           x: Int((box.midX * w).rounded()), y: Int(((1 - box.midY) * h).rounded()),
                           width: Int((box.width * w).rounded()), height: Int((box.height * h).rounded()),
                           confidence: candidate.confidence)
        }
        return lines.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    /// OCR often reads Latin capitals as look-alike Cyrillic/Greek letters
    /// ("АВС" for "ABC"); fold them before comparing.
    static func normalize(_ s: String) -> String {
        let map: [Character: Character] = [
            "А": "A", "В": "B", "С": "C", "Е": "E", "Н": "H", "К": "K", "М": "M", "О": "O", "Р": "P", "Т": "T",
            "Х": "X", "У": "Y", "а": "a", "с": "c", "е": "e", "о": "o", "р": "p", "х": "x", "у": "y", "і": "i",
            "Α": "A", "Β": "B", "Ε": "E", "Η": "H", "Ι": "I", "Κ": "K", "Μ": "M", "Ν": "N", "Ο": "O", "Ρ": "P",
            "Τ": "T", "Χ": "X", "Υ": "Y", "Ζ": "Z", "ο": "o", "—": "-", "–": "-",
        ]
        return String(s.map { map[$0] ?? $0 }).lowercased()
    }

    /// Best match for `text`: exact beats contains; among partial matches the
    /// one closest in length wins ("ABC" prefers "A ABC" over "ABC - India").
    static func find(_ text: String, in lines: [OCRLine], index: Int = 0) -> OCRLine? {
        let wanted = normalize(text)
        let exact = lines.filter { normalize($0.text) == wanted }
        let partial = lines.filter { let t = normalize($0.text); return t != wanted && t.contains(wanted) }
        let ranked = exact.sorted { $0.confidence > $1.confidence }
            + partial.sorted {
                let a = abs($0.text.count - text.count), b = abs($1.text.count - text.count)
                return a != b ? a < b : $0.confidence > $1.confidence
            }
        return index < ranked.count ? ranked[index] : nil
    }

    /// Tiny grayscale fingerprint used to detect screen changes.
    static func fingerprint(_ image: CGImage) -> [UInt8] {
        let w = 96, h = 60
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return []
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var total = 0
        for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count * 255)
    }
}

extension CGImage {
    /// PNG, optionally scaled down (scale in 0.1...1).
    func png(scale: Double = 1) -> Data? {
        var image = self
        if scale < 0.999 {
            let w = max(1, Int(Double(width) * scale)), h = max(1, Int(Double(height) * scale))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(self, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { return nil }
            image = scaled
        }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

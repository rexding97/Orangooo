import Foundation
import Vision
import ImageIO
import CoreGraphics

struct OCRBox: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct OCRLine: Codable {
    let text: String
    let confidence: Float
    let box: OCRBox
}

struct OCRResult: Codable {
    let text: String
    let lines: [OCRLine]
}

func recognize(path: String) -> OCRResult {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        return OCRResult(text: "", lines: [])
    }

    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.usesLanguageCorrection = true

    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do {
        try handler.perform([request])
    } catch {
        return OCRResult(text: "", lines: [])
    }

    guard let observations = request.results else {
        return OCRResult(text: "", lines: [])
    }

    var lines: [OCRLine] = []
    lines.reserveCapacity(observations.count)
    for observation in observations {
        guard let candidate = observation.topCandidates(1).first else { continue }
        let box = observation.boundingBox
        lines.append(OCRLine(
            text: candidate.string,
            confidence: candidate.confidence,
            box: OCRBox(
                x: Double(box.origin.x),
                y: Double(box.origin.y),
                width: Double(box.size.width),
                height: Double(box.size.height)
            )
        ))
    }

    // Vision 的 boundingBox 以左下角为原点；按从上到下、同排从左到右排序。
    lines.sort { a, b in
        let aTop = a.box.y + a.box.height
        let bTop = b.box.y + b.box.height
        if abs(aTop - bTop) > 0.02 {
            return aTop > bTop
        }
        return a.box.x < b.box.x
    }

    let text = lines.map { $0.text }.joined(separator: "\n")
    return OCRResult(text: text, lines: lines)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty {
    if let usage = "usage: ledger-ocr <image> [image...]\n".data(using: .utf8) {
        FileHandle.standardError.write(usage)
    }
    exit(2)
}

let results = args.map { recognize(path: $0) }
let encoder = JSONEncoder()
encoder.outputFormatting = [.withoutEscapingSlashes]
do {
    let data = try encoder.encode(results)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([0x0A]))
} catch {
    if let message = "ledger-ocr: encode failed: \(error)\n".data(using: .utf8) {
        FileHandle.standardError.write(message)
    }
    exit(1)
}

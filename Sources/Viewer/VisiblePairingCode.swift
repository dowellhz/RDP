import CoreGraphics
import Foundation
import Vision

enum VisiblePairingCode {
    static func read(from image: CGImage) throws -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let recognized: [(text: VNRecognizedText, bounds: CGRect)] = (request.results ?? []).compactMap { result in
            result.topCandidates(1).first.map { ($0, result.boundingBox) }
        }
        guard recognized.contains(where: {
            $0.text.string.contains("Remote Window Host") ||
                $0.text.string.contains("共享 Mac 应用窗口") ||
                $0.text.string.localizedCaseInsensitiveContains("Share Mac App Windows")
        }) else { return nil }

        let pattern = try NSRegularExpression(pattern: #"\b[0-9a-fA-F]{8}[-‐–−][0-9a-fA-F]{4}[-‐–−][0-9a-fA-F]{4}[-‐–−][0-9a-fA-F]{4}[-‐–−][0-9a-fA-F]{12}\b"#)
        var anchors: [CGRect] = []
        var candidates: [(code: String, bounds: CGRect)] = []
        for observation in recognized {
            let value = observation.text.string
            if let button = value.range(of: "复制配对码") ?? value.range(of: "Copy Pairing Code", options: .caseInsensitive) {
                let bounds = (try? observation.text.boundingBox(for: button)?.boundingBox) ?? observation.bounds
                anchors.append(bounds)
            }
            let textRange = NSRange(value.startIndex..., in: value)
            for match in pattern.matches(in: value, range: textRange) {
                guard let range = Range(match.range, in: value) else { continue }
                let code = String(value[range]).lowercased()
                    .replacingOccurrences(of: "[-‐–−]", with: "-", options: .regularExpression)
                let bounds = (try? observation.text.boundingBox(for: range)?.boundingBox) ?? observation.bounds
                candidates.append((code, bounds))
            }
        }
        let onButtonRow = candidates.filter { candidate in
            anchors.contains { anchor in
                let gap = anchor.minX - candidate.bounds.maxX
                return abs(anchor.midY - candidate.bounds.midY) <= max(0.009, anchor.height * 0.55)
                    && gap >= -0.005 && gap < 0.10
            }
        }
        let unique = Set(onButtonRow.map(\.code))
        guard unique.count == 1, let code = unique.first, UUID(uuidString: code) != nil else { return nil }
        return code
    }
}

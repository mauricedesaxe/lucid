import CoreGraphics
import Vision

/// Reads the visible text of a screenshot, on this Mac. It takes only a redacted image, so text under a mask is
/// never read.
public enum StillText {
    /// Each line of text Apple Vision finds, top to bottom.
    public static func recognize(_ image: RedactedImage) async throws -> [String] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        let lines = try await request.perform(on: image.image)
        return
            lines
            .sorted { $0.boundingBox.cgRect.maxY > $1.boundingBox.cgRect.maxY }
            .compactMap { $0.topCandidates(1).first?.string }
    }
}

import Foundation
import Testing

@testable import LucidKit

/// The rule: at every moment of the edited output, what plays is the one recording moment the edit puts there, so
/// a mark (a mask above all) shows at an output moment exactly when it shows at that recording moment, and no
/// trimmed or cut moment is ever played.
///
/// Bounded check on a 5-second recording with every edit boundary on a whole second: every trim start up to 2 s,
/// every trim end from 3 s, no cut, one cut or two cuts apart, no speed-up or one section sped up 1.5 or 2 times,
/// and every mark span on the whole seconds, open-ended ones included. Each edit is checked at recording moments
/// at the middle of every 1/16 s against an answer summed step by step, apart from StudioTimeMap.
struct StudioEditRuleTests {
    static let duration = 5.0
    static let seconds = Array(0...5).map(Double.init)
    static let spans = seconds.flatMap { a in seconds.filter { $0 > a }.map { TimeSpan(start: a, end: $0) } }
    static let marks: [TimedMark] =
        spans.map { TimedMark(mark: mark(), start: $0.start, end: $0.end) }
        + seconds.dropLast().map { TimedMark(mark: mark(), start: $0) }

    static func mark() -> StillMark {
        StillMark(
            shape: .mask(NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), .solid), color: RGBA(hex: 0x1C1C1E))
    }

    static func edits() -> [StudioEdit] {
        let cutSets: [[TimeSpan]] =
            [[]] + spans.map { [$0] } + spans.flatMap { a in spans.filter { $0.start > a.end }.map { [a, $0] } }
        let speedSets: [[SpeedSpan]] =
            [[]] + spans.flatMap { span in [1.5, 2].map { [SpeedSpan(span: span, rate: $0)] } }
        var edits: [StudioEdit] = []
        for trimStart in [0.0, 1, 2] {
            for trimEnd in [nil, 3.0, 4] {
                for cuts in cutSets {
                    for speeds in speedSets {
                        edits.append(StudioEdit(trimStart: trimStart, trimEnd: trimEnd, cuts: cuts, speeds: speeds))
                    }
                }
            }
        }
        return edits
    }

    /// Whether recording moment `s` is played, and at what speed, straight from the edit's fields.
    static func plays(_ edit: StudioEdit, at s: Double) -> (kept: Bool, rate: Double) {
        let kept =
            s >= edit.trimStart && s < edit.trimEnd(in: duration) && !edit.cuts.contains { $0.start <= s && s < $0.end }
        return (kept, edit.speeds.first { $0.span.start <= s && s < $0.span.end }?.rate ?? 1)
    }

    @Test func eachOutputMomentPlaysItsRecordingMomentWithItsMarks() {
        let step = 1.0 / 16
        var checked = 0
        for edit in Self.edits() {
            let map = StudioTimeMap(edit: edit, duration: Self.duration)
            let mapped = map.mapped(
                RecordingAnnotations(
                    video: AnnotatedVideo(name: "recording.mp4", width: 100, height: 100), marks: Self.marks))
            var output = 0.0
            var failures = 0
            for index in 0..<Int(Self.duration / step) {
                let from = Double(index) * step
                let s = from + step / 2
                let (kept, rate) = Self.plays(edit, at: s)
                let expected = kept ? output + step / 2 / rate : nil
                if kept { output += step / rate }
                let actual = map.output(at: s)
                guard let expected else {
                    if actual != nil { failures += 1 }
                    continue
                }
                guard let actual, abs(actual - expected) < 1e-9, abs(map.source(at: actual) - s) < 1e-9 else {
                    failures += 1
                    continue
                }
                let shown = Set(mapped.marks.filter { $0.isShown(from: actual, to: actual) }.map(\.id))
                let wanted = Set(Self.marks.filter { $0.isShown(from: s, to: s) }.map(\.id))
                if shown != wanted { failures += 1 }
                checked += 1
            }
            // Nothing beyond the output's end shows a mark that is not open-ended.
            let after = mapped.marks.filter { ($0.end ?? 0) > map.outputDuration + 1e-9 }
            #expect(failures == 0 && after.isEmpty && abs(map.outputDuration - output) < 1e-9, "edit \(edit)")
            if failures > 0 { return }
        }
        print("checked \(Self.edits().count) edits, \(checked) played moments")
    }
}

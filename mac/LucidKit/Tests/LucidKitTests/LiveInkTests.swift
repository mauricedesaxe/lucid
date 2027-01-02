import AppKit
import Testing

@testable import LucidKit

@MainActor
@Suite struct LiveInkTests {
    /// Every drag on the overlay whose ends are up to 8 points apart each way, or a long way apart, for each shape
    /// tool, on a whole display and on a small window: a shape is kept only when it is at least 4 points each way,
    /// an arrow only when it is at least 6 points long, so a flat or tiny drag adds no mark.
    @Test(arguments: [
        SourceRect(CGRect(x: 0, y: 0, width: 1600, height: 1000)),
        SourceRect(CGRect(x: 310, y: 180, width: 300, height: 200)),
    ])
    func aDragTooSmallToShowAddsNoMark(source: SourceRect) {
        let view = InkOverlayView(frame: .zero)
        let offsets = [-100] + Array(-8...8) + [100]
        let start = CGPoint(x: source.x + source.width / 2, y: source.y + source.height / 2)
        for tool in [MarkTool.highlight, .box, .arrow] {
            view.tool = { tool }
            for dx in offsets {
                for dy in offsets {
                    let end = CGPoint(x: start.x + Double(dx), y: start.y + Double(dy))
                    let mark = view.mark(through: [source.normalized(start), source.normalized(end)], on: source)
                    let kept =
                        tool == .arrow ? Double(dx * dx + dy * dy).squareRoot() >= 6 : abs(dx) >= 4 && abs(dy) >= 4
                    #expect(
                        (mark != nil) == kept,
                        "\(tool) dragged \(dx), \(dy) points on \(source.width) × \(source.height)")
                }
            }
        }
    }
}

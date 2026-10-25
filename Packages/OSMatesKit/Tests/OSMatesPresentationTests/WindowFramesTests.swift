import CoreGraphics
import OSMatesPresentation
import Testing

// The lease's accessory comes and goes below the title bar without changing the display's size (ADR-0077 point 12).
@Suite struct WindowFramesTests {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

    @Test func keepsTheContentSize() {
        let frame = CGRect(x: 100, y: 200, width: 800, height: 632)
        let kept = WindowFrames.keepingContent(of: frame, from: 600, to: 568, within: screen)
        #expect(kept == CGRect(x: 100, y: 168, width: 800, height: 664))
        let back = WindowFrames.keepingContent(of: kept, from: 568, to: 600, within: screen)
        #expect(back == frame)
    }

    @Test func growsDownWithinTheScreen() {
        let frame = CGRect(x: 0, y: 300, width: 800, height: 600)
        let kept = WindowFrames.keepingContent(of: frame, from: 568, to: 536, within: screen)
        #expect(kept.maxY == frame.maxY && kept.height == 632)
    }

    @Test func movesUpAtTheBottomEdge() {
        let frame = CGRect(x: 0, y: 10, width: 800, height: 600)
        let kept = WindowFrames.keepingContent(of: frame, from: 568, to: 536, within: screen)
        #expect(kept.minY == 0 && kept.height == 632 && kept.maxY == 632)
    }
}

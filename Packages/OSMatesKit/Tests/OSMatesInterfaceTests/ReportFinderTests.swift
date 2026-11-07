import AppKit
import Testing

@testable import OSMatesInterface

// Edit > Find on Show Reports opens the report's find bar, in a view no window shows (ADR-0126 point 12).
@MainActor
@Suite struct ReportFinderTests {
    @Test func findOpensTheReportsFindBar() throws {
        let finder = ReportFinder()
        let scroll = ReportTextView.scrollView(finder: finder)
        let view = try #require(finder.textView)
        #expect(view.enclosingScrollView === scroll && view.usesFindBar && !view.isEditable)
        #expect(!scroll.isFindBarVisible)

        finder.showFindBar()

        #expect(scroll.isFindBarVisible)
    }
}

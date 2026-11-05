import XCTest

// The audit's reading of what a window shows, on screens made up here; no app runs.
final class AccessibilityAuditTests: XCTestCase {
    typealias Node = UITestSupport.AuditNode

    private static let unshown = "no scroll showed it whole"
    private let window = CGRect(x: 0, y: 0, width: 800, height: 600)

    private func text(_ value: String, y: CGFloat, height: CGFloat = 16) -> Node {
        Node(type: .staticText, value: value, frame: CGRect(x: 20, y: y, width: 300, height: height))
    }

    // A window whose form scrolls under its toolbar, as a grouped form does on macOS 27.
    private func screen(_ texts: [Node], toolbarItems: [Node] = [], sheet: Node? = nil) -> UITestSupport.AuditScreen {
        let toolbar = Node(type: .toolbar, frame: CGRect(x: 0, y: 0, width: 800, height: 52), children: toolbarItems)
        let form = Node(type: .scrollView, frame: window, children: texts)
        let content = [toolbar, form] + (sheet.map { [$0] } ?? [])
        return UITestSupport.AuditScreen(
            Node(
                type: .application, frame: window,
                children: [Node(type: .window, title: "Form", frame: window, children: content)]))
    }

    private func contrast(_ node: Node) -> UITestSupport.AuditIssue {
        UITestSupport.AuditIssue(
            type: .contrast, summary: "Contrast failed",
            element: UITestSupport.AuditedElement(type: node.type, value: node.value, frame: node.frame))
    }

    func testMeasuresAToolbarItemsText() {
        let item = Node(type: .staticText, value: "Agents", frame: CGRect(x: 600, y: 18, width: 60, height: 16))
        let screen = screen([], toolbarItems: [item])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(item)], on: screen)

        XCTAssertEqual(findings.failures.count, 1)
        XCTAssertEqual(findings.failures.first?.hasSuffix(Self.unshown), false)
        XCTAssertNil(findings.nextScroll(on: screen))
    }

    func testMeasuresATextUnderTheToolbarOnceAScrollShowsIt() throws {
        let under = text("Under", y: 30)
        let first = screen([under])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(under)], on: first)
        let scroll = try XCTUnwrap(findings.nextScroll(on: first))

        XCTAssertGreaterThan(scroll.deltaY, 0)
        XCTAssertGreaterThan(scroll.point.y, 52)
        let shown = screen([text("Under", y: 30 + scroll.deltaY)])
        findings.add([], on: shown)
        XCTAssertEqual(findings.failures, [])
        XCTAssertNil(findings.nextScroll(on: shown))
    }

    func testFailsATextOnceAScrollShowsItsContrast() throws {
        let clipped = text("Clipped", y: 590)
        let first = screen([clipped])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(clipped)], on: first)
        let scroll = try XCTUnwrap(findings.nextScroll(on: first))

        XCTAssertLessThan(scroll.deltaY, 0)
        let moved = text("Clipped", y: 590 + scroll.deltaY)
        findings.add([contrast(moved)], on: screen([moved]))
        XCTAssertEqual(findings.failures.count, 1)
        XCTAssertEqual(findings.failures.first?.hasSuffix(Self.unshown), false)
    }

    func testFailsATextNoScrollMoves() {
        let clipped = text("Clipped", y: 590)
        let first = screen([clipped])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(clipped)], on: first)
        XCTAssertNotNil(findings.nextScroll(on: first))
        findings.add([contrast(clipped)], on: first)

        XCTAssertNil(findings.nextScroll(on: first))
        XCTAssertEqual(findings.failures.count, 1)
        XCTAssertEqual(findings.failures.first?.hasSuffix(Self.unshown), true)
    }

    func testFailsATextTallerThanItsScrollView() {
        let tall = text("Tall", y: 300, height: 700)
        let screen = screen([tall])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(tall)], on: screen)

        XCTAssertNil(findings.nextScroll(on: screen))
        XCTAssertEqual(findings.failures.count, 1)
        XCTAssertEqual(findings.failures.first?.hasSuffix(Self.unshown), true)
    }

    func testMeasuresATextItsWindowShows() {
        let shown = text("Shown", y: 200)
        let screen = screen([shown])
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(shown), contrast(shown)], on: screen)

        XCTAssertEqual(findings.failures.count, 1)
        XCTAssertEqual(findings.failures.first?.hasSuffix(Self.unshown), false)
        XCTAssertNil(findings.nextScroll(on: screen))
    }

    func testLeavesOutATextUnderASheet() {
        let behind = text("Behind", y: 200)
        let sheet = Node(type: .sheet, frame: CGRect(x: 200, y: 60, width: 400, height: 300))
        let screen = screen([behind], sheet: sheet)
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(behind)], on: screen)

        XCTAssertEqual(findings.failures, [])
        XCTAssertNil(findings.nextScroll(on: screen))
    }
}

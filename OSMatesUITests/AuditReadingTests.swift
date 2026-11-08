import XCTest

// The audit's reading of what a window shows, on screens made up here; no app runs. AccessibilityAuditTests audits the
// app's own windows with it.
final class AuditReadingTests: XCTestCase {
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

    // Settings in front of the library: its sheet and a menu stay, the library's text is the library's audit's.
    func testAnAuditOfAWindowLeavesTheWindowsBehindIt() {
        let settings = CGRect(x: 900, y: 100, width: 600, height: 500)
        let behind = Node(type: .staticText, value: "CPUs", frame: CGRect(x: 40, y: 200, width: 60, height: 16))
        let inSheet = Node(type: .staticText, value: "Report", frame: CGRect(x: 950, y: 200, width: 60, height: 16))
        let menu = Node(type: .menuItem, value: "Start", frame: CGRect(x: 1200, y: 10, width: 80, height: 20))
        let screen = UITestSupport.AuditScreen(
            Node(
                type: .application, frame: window,
                children: [
                    Node(
                        type: .window, title: "General", frame: settings,
                        children: [
                            Node(
                                type: .sheet, frame: CGRect(x: 920, y: 150, width: 560, height: 300),
                                children: [inSheet])
                        ]),
                    Node(type: .window, title: "OSMates", frame: window, children: [behind]),
                    Node(type: .menu, frame: CGRect(x: 1180, y: 0, width: 120, height: 40), children: [menu]),
                ]))
        var findings = UITestSupport.AuditFindings()
        findings.window = settings

        findings.add([contrast(behind), contrast(inSheet), contrast(menu)], on: screen)

        XCTAssertEqual(findings.failures.count, 2, "\(findings.failures)")
        XCTAssertFalse(findings.failures.contains { $0.contains("CPUs") || $0.contains("frame (40.0") })
    }

    // macOS 27 reads a window's title and subtitle as one; each read on its own is the title too.
    func testTakesAWindowsTitleOrSubtitleOnItsOwnAsItsTitle() {
        let frame = CGRect(x: 0, y: 6, width: 580.5, height: 52)
        let title = Node(type: .staticText, value: "dev", frame: frame)
        let subtitle = Node(type: .staticText, value: "Agents", frame: frame)
        let other = Node(type: .staticText, value: "Agent", frame: frame)
        let screen = UITestSupport.AuditScreen(
            Node(
                type: .application, frame: window,
                children: [
                    Node(type: .window, title: "dev – Agents", frame: window, children: [title, subtitle, other])
                ]))
        var findings = UITestSupport.AuditFindings()

        findings.add([contrast(title), contrast(subtitle), contrast(other)], on: screen)

        XCTAssertEqual(findings.failures.count, 1, "\(findings.failures)")
    }
}

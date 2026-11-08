import AppKit
import CoreGraphics
import XCTest

// Issues a plain SwiftUI app shows too on the same macOS build are left out (ADR-0047 point 16).
extension UITestSupport {
    // Without a handler the audit stops at its first issue; live queries of a long table take minutes, so snapshots.
    // `surface` names what was audited in a failure, where one test audits several.
    @MainActor
    static func audit(
        _ app: XCUIApplication, window: XCUIElement? = nil, surface: String? = nil, file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var findings = AuditFindings()
        findings.window = window?.frame
        var columns: [CGRect] = []
        for pass in 0..<AuditFindings.passes {
            var screen = AuditScreen(AuditNode(try app.snapshot()))
            var issues: [AuditIssue] = []
            try app.performAccessibilityAudit(for: pass == 0 ? .all : .contrast) { issue in
                issues.append(AuditIssue(issue))
                return true
            }
            // A scroll moves no column, and only the first pass asks for descriptions.
            if pass == 0 {
                columns = issues.compactMap(\.element).filter { screen.isColumn($0) }.map(\.frame)
            }
            screen.columns = columns
            findings.add(issues, on: screen)
            guard pass + 1 < AuditFindings.passes, let scroll = findings.nextScroll(on: screen) else { break }
            Self.scroll(app, scroll)
        }
        let failures = findings.failures
        if !failures.isEmpty {
            XCTContext.runActivity(named: "Accessibility hierarchy") { activity in
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.lifetime = .keepAlways
                activity.add(hierarchy)
                for picture in pixels(of: findings.contrastFrames) {
                    activity.add(picture)
                }
            }
        }
        let named = surface.map { "\($0): " } ?? ""
        XCTAssertTrue(failures.isEmpty, named + failures.joined(separator: "\n"), file: file, line: line)
    }

    // Offset from the window that holds the text, since an audited element is not looked up again.
    @MainActor
    private static func scroll(_ app: XCUIApplication, _ scroll: AuditScroll) {
        let anchor =
            app.windows.allElementsBoundByIndex.first { $0.frame == scroll.window } ?? app.windows.firstMatch
        guard anchor.exists else { return }
        let origin = anchor.frame.origin
        anchor.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: scroll.point.x - origin.x, dy: scroll.point.y - origin.y))
            .scroll(byDeltaX: 0, deltaY: scroll.deltaY)
    }

    // The pixels at each contrast finding tell a text drawn too light from one the audit measured wrong.
    @MainActor
    private static func pixels(of frames: [CGRect]) -> [XCTAttachment] {
        let screen = XCUIScreen.main.screenshot().image
        guard !frames.isEmpty, let image = screen.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }
        let scale = CGFloat(image.width) / screen.size.width
        return frames.compactMap { frame in
            let area = CGRect(
                x: (frame.minX - 4) * scale, y: (frame.minY - 4) * scale, width: (frame.width + 8) * scale,
                height: (frame.height + 8) * scale)
            guard let cropped = image.cropping(to: area) else { return nil }
            let attachment = XCTAttachment(image: NSImage(cgImage: cropped, size: .zero))
            attachment.name = "contrast at \(frame)"
            attachment.lifetime = .keepAlways
            return attachment
        }
    }

    typealias AuditSignature = (AuditIssue, AuditedElement, AuditScreen) -> Bool

    // What a plain SwiftUI app shows too; a new macOS build keeps an entry only after its own control run.
    static var systemSignatures: [AuditSignature] {
        [
            // S1, macOS 27.0.1 26A434, U2, U2b and U2c: the root group of a window or a sheet.
            { issue, element, screen in
                issue.type == .sufficientElementDescription && element.isUnnamedGroup
                    && (screen.windows.contains(element.frame) || screen.sheets.contains(element.frame))
            },
            // S2, macOS 27.0.1 26A434, U2b and U2c: NavigationSplitView's sidebar column.
            { issue, element, screen in
                issue.type == .sufficientElementDescription && screen.isColumn(element)
            },
            // S3, macOS 27.0.1 26A434, U2b and U2c: a List's section header or a Table's cell.
            { issue, element, screen in
                issue.type == .sufficientElementDescription && element.isUnnamedGroup && element.holdsOnlyAStaticText
                    && screen.outlines.contains { $0.contains(element.frame) }
            },
            // S4, macOS 27.0.1 26A434, U2, U2b and U2c: the menu bar.
            { issue, element, _ in
                issue.type == .sufficientElementDescription && element.type == .touchBar && element.frame.minY == 0
            },
            // S5, macOS 27.0.1 26A434, U2b and U2c: a text in a sidebar, active, behind another window or under a sheet.
            { issue, element, screen in
                issue.type == .contrast && element.type == .staticText
                    && screen.columns.contains { $0.contains(element.frame) }
            },
            // S6, macOS 27.0.1 26A434, U2b and U2c: a window reads its title and subtitle as one, "title – subtitle".
            { issue, element, screen in
                issue.type == .contrast && element.type == .staticText
                    && screen.titles.contains { window in
                        ([window.title] + window.title.components(separatedBy: " – ")).contains(element.value)
                            && window.frame.contains(element.frame) && element.frame.minY < window.frame.minY + 56
                    }
            },
            // S7, macOS 27.0.1 26A434, U2b and U2c: a menu Picker.
            { issue, element, _ in
                issue.type == .action && element.type == .popUpButton
            },
            // S8, macOS 27.0.1 26A434, U2c: a List's section header in a detail column.
            { issue, element, screen in
                issue.type == .parentChild && element.isUnnamedGroup && element.holdsOnlyAStaticText
                    && screen.outlines.contains { $0.contains(element.frame) }
            },
            // S9, macOS 27.0.1 26A434, U2c: a sidebar's search field.
            { issue, element, _ in
                issue.type == .sufficientElementDescription && element.isUnnamedGroup && element.holdsOnlyASearchField
            },
            // S10, macOS 27.0.1 26A434, U2c: ContentUnavailableView's title alone in a detail column.
            { issue, element, screen in
                issue.type == .contrast && element.type == .staticText && screen.detailTexts.contains(element.frame)
            },
        ]
    }

    struct AuditIssue {
        var type: XCUIAccessibilityAuditType
        var summary: String
        // Nil once the element is gone, and then never dropped.
        var element: AuditedElement?
    }

    struct AuditedElement {
        var type: XCUIElement.ElementType
        var identifier = ""
        var label = ""
        var value = ""
        var frame: CGRect
        var holdsOnlyAStaticText = false
        var holdsOnlyASearchField = false

        var isUnnamedGroup: Bool { type == .group && identifier.isEmpty && label.isEmpty }

        var key: ElementKey {
            ElementKey(type: type, identifier: identifier, label: label, value: value, frame: frame)
        }
    }

    // An element across an audit's passes: a scroll moves it up or down and changes nothing else of it.
    struct ElementKey: Hashable {
        var type: XCUIElement.ElementType
        var identifier: String
        var label: String
        var value: String
        var minX: CGFloat
        var width: CGFloat
        var height: CGFloat

        init(type: XCUIElement.ElementType, identifier: String, label: String, value: String, frame: CGRect) {
            self.type = type
            self.identifier = identifier
            self.label = label
            self.value = value
            minX = frame.minX
            width = frame.width
            height = frame.height
        }
    }

    struct AuditNode {
        var type: XCUIElement.ElementType
        var identifier = ""
        var label = ""
        var value = ""
        var title = ""
        var frame: CGRect
        var children: [AuditNode] = []

        var key: ElementKey {
            ElementKey(type: type, identifier: identifier, label: label, value: value, frame: frame)
        }
    }

    struct AuditScroll {
        var point: CGPoint
        var deltaY: CGFloat
        var window: CGRect?
    }

    // What an audit's passes found: the issues to report, and the contrast of each text its window did not show whole.
    struct AuditFindings {
        static let passes = 8
        // The window the audit is of; nil for every window.
        var window: CGRect?
        private(set) var contrastFrames: [CGRect] = []
        private var reported: [String] = []
        private var reportedIssues: Set<IssueKey> = []
        private var hidden: [(key: ElementKey, description: String)] = []
        // Every element a pass showed whole, whose contrast that pass measured.
        private var shown: Set<ElementKey> = []
        // A text that its scroll did not move, or that no scroll can show whole.
        private var stuck: Set<ElementKey> = []
        private var target: (key: ElementKey, minY: CGFloat)?

        private struct IssueKey: Hashable {
            var type: UInt64
            var summary: String
            var element: ElementKey?
        }

        var failures: [String] {
            reported
                + hidden.filter { !shown.contains($0.key) }.map { "\($0.description), and no scroll showed it whole" }
        }

        mutating func add(_ issues: [AuditIssue], on screen: AuditScreen) {
            shown.formUnion(screen.shownElements)
            let signatures = UITestSupport.systemSignatures
            for issue in issues {
                if let element = issue.element {
                    if let window, let holder = screen.window(of: element), holder != window {
                        continue
                    }
                    if signatures.contains(where: { $0(issue, element, screen) }) {
                        continue
                    }
                    if issue.type == .contrast, screen.isDimmed(element) {
                        continue
                    }
                    if issue.type == .contrast, screen.isOutOfView(element) {
                        if !hidden.contains(where: { $0.key == element.key }) {
                            hidden.append((element.key, screen.describe(issue)))
                        }
                        continue
                    }
                }
                let key = IssueKey(type: issue.type.rawValue, summary: issue.summary, element: issue.element?.key)
                if reportedIssues.insert(key).inserted {
                    reported.append(screen.describe(issue))
                    if issue.type == .contrast, let frame = issue.element?.frame {
                        contrastFrames.append(frame)
                    }
                }
            }
        }

        mutating func nextScroll(on screen: AuditScreen) -> AuditScroll? {
            for text in hidden where !shown.contains(text.key) && !stuck.contains(text.key) {
                guard let next = screen.scroll(showing: text.key),
                    text.key != target?.key || next.minY != target?.minY
                else {
                    stuck.insert(text.key)
                    continue
                }
                target = (text.key, next.minY)
                return next.scroll
            }
            return nil
        }
    }

    // The frames read before the audit, and the sidebar columns among its issues.
    struct AuditScreen {
        var windows: [CGRect] = []
        var sheets: [CGRect] = []
        var outlines: [CGRect] = []
        var titles: [(frame: CGRect, title: String)] = []
        // The only text of a split view's detail column, as ContentUnavailableView with a title alone shows it.
        var detailTexts: [CGRect] = []
        var columns: [CGRect] = []
        private var placements: [Placement] = []

        // Where an element is drawn: what clips it, and what draws over it.
        private struct Placement {
            var key: ElementKey
            var frame: CGRect
            var window: CGRect?
            // The window it is in, also within a sheet of that window.
            var topWindow: CGRect?
            var clip: CGRect?
            // The toolbar of its window, for content under it; nil for the toolbar's own items.
            var toolbar: CGRect?
            // In a window or a sheet that shows a sheet of its own, outside that sheet: the system dims it.
            var isBehindASheet = false

            // Its window, within its scroll view and below the toolbar.
            var visible: CGRect? {
                guard let window else { return nil }
                var area = clip.map { $0.intersection(window) } ?? window
                if let toolbar, toolbar.intersects(area) {
                    let top = max(area.minY, toolbar.maxY)
                    area = CGRect(x: area.minX, y: top, width: area.width, height: max(0, area.maxY - top))
                }
                return area
            }

            var isShown: Bool {
                !isBehindASheet && visible.map { $0.contains(frame) } != false
            }
        }

        init(_ app: AuditNode) {
            visit(app, as: Placement(key: app.key, frame: app.frame))
        }

        private mutating func visit(_ node: AuditNode, as placement: Placement) {
            var inner = placement
            switch node.type {
            case .window:
                windows.append(node.frame)
                titles.append((node.frame, node.title))
                inner.window = node.frame
                inner.topWindow = node.frame
                inner.toolbar = node.children.first { $0.type == .toolbar }?.frame
                inner.clip = nil
            // A sheet is drawn above its window's toolbar and content.
            case .sheet:
                sheets.append(node.frame)
                inner.window = node.frame
                inner.toolbar = nil
                inner.clip = nil
                inner.isBehindASheet = false
            case .outline:
                outlines.append(node.frame)
            case .scrollView:
                inner.clip = node.frame
            case .splitGroup:
                for group in node.children where group.type == .group && group.children.count == 1 {
                    if group.children[0].type == .staticText {
                        detailTexts.append(group.children[0].frame)
                    }
                }
            default:
                break
            }
            placements.append(placement)
            let showsASheet = [.window, .sheet].contains(node.type) && node.children.contains { $0.type == .sheet }
            for child in node.children {
                var next = inner
                next.key = child.key
                next.frame = child.frame
                if child.type == .toolbar {
                    next.toolbar = nil
                }
                if showsASheet, child.type != .sheet {
                    next.isBehindASheet = true
                }
                visit(child, as: next)
            }
        }

        private func placement(of element: AuditedElement) -> Placement? {
            placements.first { $0.key.type == element.type && $0.frame == element.frame }
        }

        // Nil for what no window holds, as a menu.
        func window(of element: AuditedElement) -> CGRect? {
            placement(of: element)?.topWindow
        }

        // The system dims a window or a sheet under a sheet of its own.
        func isDimmed(_ element: AuditedElement) -> Bool {
            placement(of: element)?.isBehindASheet == true
        }

        // Out of view or under the toolbar's material: the audit measured what the system drew there.
        func isOutOfView(_ element: AuditedElement) -> Bool {
            guard let area = placement(of: element)?.visible else { return false }
            return !area.contains(element.frame)
        }

        var shownElements: Set<ElementKey> {
            Set(placements.filter(\.isShown).map(\.key))
        }

        // The scroll that brings a text to the middle of what its scroll view shows; nil when it cannot show it whole.
        func scroll(showing key: ElementKey) -> (scroll: AuditScroll, minY: CGFloat)? {
            guard let placement = placements.first(where: { $0.key == key && $0.clip != nil }),
                !placement.isBehindASheet, let area = placement.visible, placement.frame.height < area.height - 16
            else { return nil }
            let frame = placement.frame
            // Inside the area, next to the text, so that the event goes to the text's scroll view.
            let point = CGPoint(
                x: min(max(frame.midX, area.minX + 8), area.maxX - 8),
                y: frame.midY > area.midY ? area.maxY - 8 : area.minY + 8)
            return (AuditScroll(point: point, deltaY: area.midY - frame.midY, window: placement.topWindow), frame.minY)
        }

        func isColumn(_ frame: CGRect, of window: CGRect) -> Bool {
            frame.minX == window.minX && frame.minY == window.minY && frame.height == window.height
                && frame.width < window.width
        }

        func isColumn(_ element: AuditedElement) -> Bool {
            element.isUnnamedGroup && windows.contains { isColumn(element.frame, of: $0) }
        }

        func describe(_ issue: AuditIssue) -> String {
            let types: [(XCUIAccessibilityAuditType, String)] = [
                (.contrast, "contrast"), (.elementDetection, "element detection"), (.hitRegion, "hit region"),
                (.sufficientElementDescription, "element description"), (.action, "action"),
                (.parentChild, "parent child"),
            ]
            let type = types.first { $0.0 == issue.type }?.1 ?? "audit \(issue.type.rawValue)"
            guard let element = issue.element else {
                return "\(type): \(issue.summary), no element"
            }
            let elementTypes: [XCUIElement.ElementType: String] = [
                .group: "group", .other: "other", .staticText: "static text", .image: "image", .button: "button",
                .window: "window", .scrollView: "scroll view", .table: "table", .cell: "cell",
            ]
            let elementType = elementTypes[element.type] ?? "element type \(element.type.rawValue)"
            let frame = element.frame
            return "\(type): \(issue.summary): \(elementType), identifier '\(element.identifier)', label "
                + "'\(element.label)', frame \(frame)\(windows.contains(frame) ? " (its window)" : "")"
                + (sheets.contains(frame) ? " (its sheet)" : "")
        }
    }
}

// The keyboard alone, as design 2.5's flows run with Full Keyboard Access (design 7.3).
extension UITestSupport {
    // Tab reaches every control only with Keyboard navigation on, which AppKit reads from the person's global settings
    // alone: `-AppleKeyboardUIMode 2` in the argument or the app's domain leaves it off.
    static let keyboardNavigationOff =
        "Keyboard navigation is off: turn it on in System Settings > Keyboard for the keyboard walks."

    @MainActor
    static var hasKeyboardNavigation: Bool {
        NSApplication.shared.isFullKeyboardAccessEnabled
    }

    // A menu's item chosen with a click, where a test only needs the command done.
    @MainActor
    static func choose(_ menu: String, _ title: String, in app: XCUIApplication) {
        let bar = app.menuBars.menuBarItems[menu]
        bar.click()
        bar.menuItems[title].click()
    }

    // What has the keyboard's focus, read through the Accessibility API: XCTest declares no focus attribute on macOS.
    // The runner needs Accessibility for it.
    struct KeyboardFocus {
        var identifier = ""
        var role = ""
        var words = ""
        var frame: CGRect?

        // By its identifier when it has one, else by where it is drawn.
        @MainActor
        func isOn(_ element: XCUIElement) -> Bool {
            guard element.exists else { return false }
            let target = element.identifier
            if !target.isEmpty { return identifier == target }
            guard let frame else { return false }
            let expected = element.frame
            return abs(frame.minX - expected.minX) <= 1 && abs(frame.minY - expected.minY) <= 1
                && abs(frame.width - expected.width) <= 1 && abs(frame.height - expected.height) <= 1
        }

        var description: String {
            if !identifier.isEmpty { return identifier }
            return words.isEmpty ? role : "'\(words)'"
        }
    }

    struct UnreadableFocus: Error {
        var error: AXError
    }

    // The active app's focus, from the system-wide element: XCUIApplication gives no process identifier. Nil when
    // nothing has the focus, or when another app is in front.
    @MainActor
    static func keyboardFocus(in app: XCUIApplication) -> Result<KeyboardFocus?, UnreadableFocus> {
        guard app.state == .runningForeground else { return .success(nil) }
        var value: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value)
        switch read {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .success(nil) }
            let focused = unsafeDowncast(value, to: AXUIElement.self)
            var focus = KeyboardFocus(
                identifier: attribute(kAXIdentifierAttribute, of: focused) ?? "",
                role: attribute(kAXRoleAttribute, of: focused) ?? "")
            focus.words =
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].lazy
                .compactMap { (name: String) -> String? in attribute(name, of: focused) }
                .first { !$0.isEmpty } ?? ""
            focus.frame = frame(of: focused)
            return .success(focus)
        case .noValue, .attributeUnsupported:
            return .success(nil)
        default:
            return .failure(UnreadableFocus(error: read))
        }
    }

    private static func attribute(_ name: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
            AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
            let position, let size, CFGetTypeID(position) == AXValueGetTypeID(),
            CFGetTypeID(size) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
            AXValueGetValue(unsafeDowncast(size, to: AXValue.self), .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    // Whether `element` has the keyboard's focus; a focus the app cannot be asked for fails the test by its error.
    @MainActor
    static func hasFocus(
        _ element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) -> Bool {
        switch keyboardFocus(in: app) {
        case .success(let focus):
            return focus?.isOn(element) == true
        case .failure(let error):
            XCTFail(
                "The app's focus is unreadable, AXError \(error.error.rawValue). \(notTrusted)", file: file, line: line)
            return false
        }
    }

    // What has the keyboard's focus, by its identifier, else its words, else its role.
    @MainActor
    static func focusDescription(in app: XCUIApplication) -> String {
        switch keyboardFocus(in: app) {
        case .success(let focus?): focus.description
        case .success(nil): "nothing"
        case .failure(let error): "AXError \(error.error.rawValue)"
        }
    }

    // Tab, or Shift-Tab, until `element` has the keyboard's focus; a failure names each stop on the way.
    @MainActor
    static func tab(
        to element: XCUIElement, in app: XCUIApplication, backwards: Bool = false, limit: Int = 40,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        if case .failure(let error) = keyboardFocus(in: app) {
            XCTFail(
                "The app's focus is unreadable, AXError \(error.error.rawValue). \(notTrusted)", file: file, line: line)
            return
        }
        var stops: [String] = []
        for _ in 0..<limit where !hasFocus(element, in: app, file: file, line: line) {
            app.typeKey(.tab, modifierFlags: backwards ? .shift : [])
            stops.append(focusDescription(in: app))
        }
        let target = element.identifier.isEmpty ? element.label : element.identifier
        XCTAssertTrue(
            hasFocus(element, in: app, file: file, line: line),
            "\(backwards ? "Shift-Tab" : "Tab") did not reach \(target) in \(limit) presses; it went to "
                + stops.joined(separator: ", "), file: file, line: line)
    }

    // A toolbar item: ⌃F5 moves the focus to the window's toolbar, as Keyboard Shortcuts has it by default, then Tab
    // goes from item to item: Tab alone stays out of a window's toolbar.
    @MainActor
    static func toolbar(
        to element: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), element.identifier, file: file, line: line)
        if !hasFocus(element, in: app, file: file, line: line) {
            app.typeKey(.F5, modifierFlags: .control)
        }
        tab(to: element, in: app, file: file, line: line)
    }

    // A focused pop-up button's item: Space opens its menu, the title typed selects it and Return chooses it; the pop-up
    // keeps the focus.
    @MainActor
    static func chooseInMenu(
        _ title: String, of popUp: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        app.typeKey(" ", modifierFlags: [])
        let item = popUp.menuItems[title]
        XCTAssertTrue(
            item.waitForExistence(timeout: 5), "the menu of \(popUp.identifier) has \(title)", file: file, line: line)
        app.typeText(title)
        XCTAssertTrue(item.isSelected, "typing selects \(title)", file: file, line: line)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(item.waitForNonExistence(timeout: 5), "Return chose \(title)", file: file, line: line)
    }

    // The arrow keys, down then up, until `row` is selected in the list or table that has the focus.
    @MainActor
    static func arrow(
        to row: XCUIElement, in app: XCUIApplication, limit: Int = 30, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for key in [XCUIKeyboardKey.downArrow, .upArrow] {
            for _ in 0..<limit where !row.isSelected {
                app.typeKey(key, modifierFlags: [])
            }
        }
        XCTAssertTrue(row.isSelected, "the arrows did not select \(row.identifier)", file: file, line: line)
    }

    // A menu's item through the menu bar's keyboard focus, ⌃F2, for a command with no shortcut: the arrows to the
    // menu, Down to open it, its title typed to select the item, then Return.
    @MainActor
    static func chooseWithKeyboard(
        _ menu: String, _ title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line
    ) {
        let bar = app.menuBars.menuBarItems[menu]
        app.typeKey(.F2, modifierFlags: .control)
        let count = app.menuBars.menuBarItems.count
        for _ in 0..<count where !bar.isSelected {
            app.typeKey(.rightArrow, modifierFlags: [])
        }
        XCTAssertTrue(bar.isSelected, "⌃F2 and the arrows did not reach the \(menu) menu", file: file, line: line)
        app.typeKey(.downArrow, modifierFlags: [])
        let item = bar.menuItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(menu) > \(title)", file: file, line: line)
        app.typeText(title)
        XCTAssertTrue(item.isSelected, "typing selects \(menu) > \(title)", file: file, line: line)
        app.typeKey(.return, modifierFlags: [])
    }
}

extension UITestSupport.AuditIssue {
    @MainActor
    init(_ issue: XCUIAccessibilityAuditIssue) {
        self.init(
            type: issue.auditType, summary: issue.compactDescription,
            element: issue.element.flatMap { try? $0.snapshot() }.map(UITestSupport.AuditedElement.init))
    }
}

extension UITestSupport.AuditedElement {
    @MainActor
    init(_ element: any XCUIElementSnapshot) {
        self.init(
            type: element.elementType, identifier: element.identifier, label: element.label,
            value: element.value as? String ?? "", frame: element.frame)
        if isUnnamedGroup {
            let only = element.children.count == 1 ? element.children[0].elementType : nil
            holdsOnlyAStaticText = only == .staticText
            holdsOnlyASearchField = only == .searchField
        }
    }
}

extension UITestSupport.AuditNode {
    @MainActor
    init(_ snapshot: any XCUIElementSnapshot) {
        self.init(
            type: snapshot.elementType, identifier: snapshot.identifier, label: snapshot.label,
            value: snapshot.value as? String ?? "", title: snapshot.title, frame: snapshot.frame,
            children: snapshot.children.map { Self($0) })
    }
}

import CoreGraphics
import XCTest

// An audit fails once with every issue and the accessibility hierarchy, but for what a plain SwiftUI app shows too on
// the same macOS build in the same window state (ADR-0047 point 16).
extension UITestSupport {
    // Without a handler the audit stops at its first issue.
    @MainActor
    static func audit(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) throws {
        var screen = AuditScreen(
            windows: app.windows.allElementsBoundByIndex.map(\.frame),
            sheets: app.sheets.allElementsBoundByIndex.map(\.frame),
            outlines: app.outlines.allElementsBoundByIndex.map(\.frame),
            titles: app.windows.allElementsBoundByIndex.map { (frame: $0.frame, title: $0.title) },
            detailTexts: app.splitGroups.allElementsBoundByIndex.flatMap { split in
                split.children(matching: .group).allElementsBoundByIndex.compactMap { group in
                    let children = group.children(matching: .any)
                    guard children.count == 1, children.element(boundBy: 0).elementType == .staticText else {
                        return nil
                    }
                    return children.element(boundBy: 0).frame
                }
            })
        var issues: [AuditIssue] = []
        try app.performAccessibilityAudit { issue in
            issues.append(AuditIssue(issue))
            return true
        }
        let columns = issues.compactMap(\.element).filter { screen.isColumn($0) }.map(\.frame)
        screen.columns = columns
        let signatures = systemSignatures
        let left = issues.filter { issue in
            guard let element = issue.element else { return true }
            return !signatures.contains { $0(issue, element, screen) }
        }
        if !left.isEmpty {
            XCTContext.runActivity(named: "Accessibility hierarchy") { activity in
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.lifetime = .keepAlways
                activity.add(hierarchy)
            }
        }
        XCTAssertTrue(left.isEmpty, left.map(screen.describe).joined(separator: "\n"), file: file, line: line)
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
            // S6, macOS 27.0.1 26A434, U2b and U2c: a window's title.
            { issue, element, screen in
                issue.type == .contrast && element.type == .staticText
                    && screen.titles.contains { window in
                        element.value == window.title && window.frame.contains(element.frame)
                            && element.frame.minY < window.frame.minY + 56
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

        @MainActor
        init(_ issue: XCUIAccessibilityAuditIssue) {
            type = issue.auditType
            summary = issue.compactDescription
            element = issue.element.flatMap { $0.exists ? AuditedElement($0) : nil }
        }
    }

    struct AuditedElement {
        var type: XCUIElement.ElementType
        var identifier: String
        var label: String
        var value: String
        var frame: CGRect
        var holdsOnlyAStaticText = false
        var holdsOnlyASearchField = false

        var isUnnamedGroup: Bool { type == .group && identifier.isEmpty && label.isEmpty }

        @MainActor
        init(_ element: XCUIElement) {
            type = element.elementType
            identifier = element.identifier
            label = element.label
            value = element.value as? String ?? ""
            frame = element.frame
            if isUnnamedGroup {
                let children = element.children(matching: .any)
                let only = children.count == 1 ? children.element(boundBy: 0).elementType : nil
                holdsOnlyAStaticText = only == .staticText
                holdsOnlyASearchField = only == .searchField
            }
        }
    }

    // The frames read before the audit, and the sidebar columns among its issues.
    struct AuditScreen {
        var windows: [CGRect]
        var sheets: [CGRect]
        var outlines: [CGRect]
        var titles: [(frame: CGRect, title: String)]
        // The only text of a split view's detail column, as ContentUnavailableView with a title alone shows it.
        var detailTexts: [CGRect]
        var columns: [CGRect] = []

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

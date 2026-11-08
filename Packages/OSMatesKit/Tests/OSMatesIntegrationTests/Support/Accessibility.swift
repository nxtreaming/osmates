import AppKit
import ApplicationServices
import Foundation

// Without the Accessibility grant the suites that press the sheet are off and the person checks it by hand.
enum Accessibility {
    static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func application(_ bundleIdentifier: String) -> AXUIElement? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first.map {
            AXUIElementCreateApplication($0.processIdentifier)
        }
    }

    static func attribute<Value>(
        _ element: AXUIElement, _ name: String, errors: (String) -> Void = { _ in }
    ) -> Value? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        guard result == .success else {
            errors("\(name): AXError \(result.rawValue)")
            return nil
        }
        return value as? Value
    }

    // The first element below `root` with this identifier, breadth first.
    static func element(
        _ identifier: String, in root: AXUIElement, errors: (String) -> Void = { _ in }
    ) -> AXUIElement? {
        var queue = [root] + ((attribute(root, kAXWindowsAttribute, errors: errors) as [AXUIElement]?) ?? [])
        var seen = 0
        while !queue.isEmpty, seen < 5000 {
            let element = queue.removeFirst()
            seen += 1
            if (attribute(element, kAXIdentifierAttribute, errors: errors) as String?) == identifier {
                return element
            }
            queue += (attribute(element, kAXChildrenAttribute, errors: errors) as [AXUIElement]?) ?? []
        }
        return nil
    }

    static func waitForElement(
        _ identifier: String, in bundleIdentifier: String, timeout: Duration = .seconds(30)
    ) async throws -> AXUIElement? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let app = application(bundleIdentifier), let found = element(identifier, in: app) {
                return found
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    static func dump(_ root: AXUIElement) -> String {
        var lines: [String] = []
        let errors: (String) -> Void = { lines.append($0) }
        let windows: [AXUIElement] = attribute(root, kAXWindowsAttribute, errors: errors) ?? []
        lines.append("Windows: \(windows.count)")
        var queue = [(root, 0)] + windows.map { ($0, 1) }
        var seen = 0
        while !queue.isEmpty, seen < 5000 {
            let (element, depth) = queue.removeFirst()
            seen += 1
            var fields: [String] = []
            for name in [kAXRoleAttribute, kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                let value: String? = attribute(element, name, errors: errors)
                fields.append("\(name)=\(value ?? "nil")")
            }
            lines.append("depth \(depth): " + fields.joined(separator: "; "))
            let children: [AXUIElement] = attribute(element, kAXChildrenAttribute, errors: errors) ?? []
            queue += children.map { ($0, depth + 1) }
        }
        if !queue.isEmpty { lines.append("Tree truncated at 5000 elements") }
        return lines.joined(separator: "\n")
    }

    static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    static func title(of element: AXUIElement) -> String? {
        attribute(element, kAXTitleAttribute) ?? attribute(element, kAXDescriptionAttribute)
    }

    // What a text shows.
    static func value(of element: AXUIElement) -> String? {
        attribute(element, kAXValueAttribute) ?? title(of: element)
    }

    // Opens the pop-up button at or below `element` and presses its item of that title.
    static func choose(_ item: String, in element: AXUIElement) async throws -> Bool {
        var queue = [element]
        var popUp: AXUIElement?
        while !queue.isEmpty, popUp == nil {
            let next = queue.removeFirst()
            if (attribute(next, kAXRoleAttribute) as String?) == kAXPopUpButtonRole {
                popUp = next
            }
            queue += (attribute(next, kAXChildrenAttribute) as [AXUIElement]?) ?? []
        }
        guard let popUp, press(popUp) else { return false }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let menus = (attribute(popUp, kAXChildrenAttribute) as [AXUIElement]?) ?? []
            let items = menus.flatMap { (attribute($0, kAXChildrenAttribute) as [AXUIElement]?) ?? [] }
            if let found = items.first(where: { title(of: $0) == item }) {
                return press(found)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position: AXValue = attribute(element, kAXPositionAttribute),
            let size: AXValue = attribute(element, kAXSizeAttribute)
        else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        AXValueGetValue(position, .cgPoint, &point)
        AXValueGetValue(size, .cgSize, &extent)
        return CGRect(origin: point, size: extent)
    }

    // Moves the real pointer: a click as the person makes one.
    static func click(at point: CGPoint) {
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }
}

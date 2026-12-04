import Foundation

// A guest's controls, read through UI Automation in Windows, AX in macOS and AT-SPI on a Linux desktop, and actions on
// them by ref (ADR-0058, ADR-0081, ADR-0146).

public enum AccessibilityScope: String, Codable, Hashable, Sendable, CaseIterable {
    // The window with the focus and, in front of it, its menus and popups.
    case focused
    // Every window front to back.
    case screen
    // The subtree of a ref.
    case element
}

public enum AccessibilityLimits {
    public static let depths = 1...100
    public static let elementCounts = 1...2000
    public static let timeouts: ClosedRange<Duration> = .milliseconds(500)...(.seconds(20))
    public static let defaultDepth = 30
    public static let defaultElements = 500
    public static let defaultTimeout = Duration.seconds(5)
    public static let maximumSetValue = 256 * 1024
    // UTF-8 bytes of what the agent sends; it cuts names at 512 characters, values at 1024, ids at 256 and types at
    // 64.
    public static let maximumName = 2048
    public static let maximumIdentifier = 1024
    public static let maximumNative = 256
    public static let maximumApp = 1024
    public static let maximumValue = 4096
    // The agent's answer comes after the walk stops at its deadline, which may run up to two seconds over before its
    // helper gives up on a stuck provider.
    public static let lateness = Duration.seconds(3)
    // Any engine's display rule falls within these sides.
    public static let displays = DisplaySpec.limits(engine: .virtualization, system: nil)
}

// WAI-ARIA 1.2 role names, by OSMates' own table from each system's control types; text, titlebar and thumb have no
// ARIA role. AX and AT-SPI give heading and switch.
public enum AccessibilityRole: String, Codable, Hashable, Sendable, CaseIterable {
    case button, checkbox, columnheader, combobox, dialog, document, generic, grid, group, heading, img, link, list
    case listitem, menu, menubar, menuitem, progressbar, radio, row, scrollbar, separator, slider, spinbutton, status
    case `switch`, tab, table, tablist, text, textbox, thumb, titlebar, toolbar, tooltip, tree, treeitem, window
}

public enum AccessibilityState: String, Codable, Hashable, Sendable, CaseIterable {
    case focused, focusable, disabled, offscreen, selected, checked, mixed, expanded, collapsed, readOnly, password
    // The window does not read its messages; its controls are not listed.
    case unresponsive
    // The window is out of the agent's reach: of a higher integrity level in Windows, as an elevated program, which
    // UIPI keeps out, or of another user in macOS.
    case denied
    // A modal window blocks it.
    case blocked
}

public enum AccessibilityTruncation: String, Codable, Hashable, Sendable, CaseIterable {
    case depth, elements, time, size
}

public enum ElementActionKind: String, Codable, Hashable, Sendable, CaseIterable {
    case invoke, toggle, expand, collapse, select, setValue, focus, scrollIntoView
}

// Pixels of one of the machine's displays; a box without one is display 0's, which is how it is encoded too (ADR-0226).
public struct ElementBox: Codable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var display: Int

    public init(x: Int, y: Int, width: Int, height: Int, display: Int = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.display = display
    }

    public var center: DisplayPoint {
        DisplayPoint(x: x + width / 2, y: y + height / 2, display: display)
    }

    private enum CodingKeys: String, CodingKey {
        case x, y, width, height, display
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        x = try container.decode(Int.self, forKey: .x)
        y = try container.decode(Int.self, forKey: .y)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        display = try container.decodeIfPresent(Int.self, forKey: .display) ?? 0
        guard DisplaySpec.indices.contains(display) else {
            throw DecodingError.dataCorruptedError(
                forKey: .display, in: container, debugDescription: "Displays count from 0 to 3.")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        if display != 0 {
            try container.encode(display, forKey: .display)
        }
    }
}

public struct AccessibilityElement: Codable, Hashable, Sendable {
    // A tag of five lowercase letters, which a new session helper or epoch changes, and a number.
    public var ref: String
    // 0 for a root; the array is in preorder.
    public var depth: Int
    public var role: AccessibilityRole
    // The system's own type, such as UIA's control type or AX's role and subrole.
    public var native: String
    public var name: String
    public var identifier: String?
    public var value: String?
    public var isValueCut: Bool
    public var box: ElementBox?
    public var states: [AccessibilityState]
    public var actions: [ElementActionKind]
    // The program, on a root and where it differs from the element's parent.
    public var app: String?
    // Its children were not walked.
    public var isCut: Bool
    // A skeleton's count of its listed children, the host's own (ADR-0142).
    public var children: Int?

    public init(
        ref: String, depth: Int, role: AccessibilityRole, native: String, name: String, identifier: String? = nil,
        value: String? = nil, isValueCut: Bool = false, box: ElementBox? = nil, states: [AccessibilityState] = [],
        actions: [ElementActionKind] = [], app: String? = nil, isCut: Bool = false, children: Int? = nil
    ) {
        self.ref = ref
        self.depth = depth
        self.role = role
        self.native = native
        self.name = name
        self.identifier = identifier
        self.value = value
        self.isValueCut = isValueCut
        self.box = box
        self.states = states
        self.actions = actions
        self.app = app
        self.isCut = isCut
        self.children = children
    }

    public static func isRef(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return (6...15).contains(bytes.count) && bytes[..<5].allSatisfy { (0x61...0x7A).contains($0) }
            && bytes[5...].allSatisfy { (0x30...0x39).contains($0) }
    }

    // The guest is untrusted: bounded strings, without control characters where they are printed as they are.
    func validate(displayWidth: Int?, displayHeight: Int?) throws {
        guard Self.isRef(ref) else { throw AccessibilityError.invalidTree("a ref \(GuestText.quoted(ref))") }
        for (field, text, limit) in [
            ("name", name, AccessibilityLimits.maximumName),
            ("id", identifier ?? "", AccessibilityLimits.maximumIdentifier),
            ("native type", native, AccessibilityLimits.maximumNative),
            ("app", app ?? "", AccessibilityLimits.maximumApp),
        ] {
            guard text.utf8.count <= limit else {
                throw AccessibilityError.invalidTree("\(ref)'s \(field) of \(text.utf8.count) bytes")
            }
            guard !GuestText.hasControlCharacters(text) else {
                throw AccessibilityError.invalidTree("\(ref)'s \(field) holds a control character")
            }
        }
        if let value, value.utf8.count > AccessibilityLimits.maximumValue {
            throw AccessibilityError.invalidTree("\(ref)'s value of \(value.utf8.count) bytes")
        }
        if let box {
            let widest = AccessibilityLimits.displays
            // A box on another display than the tree's first is held to the largest display (ADR-0226).
            let width = box.display == 0 ? displayWidth ?? widest.widths.upperBound : widest.widths.upperBound
            let height = box.display == 0 ? displayHeight ?? widest.heights.upperBound : widest.heights.upperBound
            // Without a sum, which a guest's numbers near Int.max would overflow.
            guard box.x >= 0, box.y >= 0, box.width > 0, box.height > 0, box.width <= width,
                box.x <= width - box.width, box.height <= height, box.y <= height - box.height
            else { throw AccessibilityError.invalidTree("\(ref)'s box \(box) is not on the display") }
        }
        guard Set(states).count == states.count, Set(actions).count == actions.count else {
            throw AccessibilityError.invalidTree("\(ref) lists a state or an action twice")
        }
    }
}

public struct AccessibilityTreeRequest: Codable, Hashable, Sendable {
    public var scope: AccessibilityScope
    // Only with scope element.
    public var ref: String?
    public var maximumDepth: Int
    // Every element walked counts, also those not listed.
    public var maximumElements: Int
    public var includesOffscreen: Bool
    public var timeout: Duration

    public init(
        scope: AccessibilityScope = .focused, ref: String? = nil,
        maximumDepth: Int = AccessibilityLimits.defaultDepth,
        maximumElements: Int = AccessibilityLimits.defaultElements, includesOffscreen: Bool = false,
        timeout: Duration = AccessibilityLimits.defaultTimeout
    ) {
        self.scope = scope
        self.ref = ref
        self.maximumDepth = maximumDepth
        self.maximumElements = maximumElements
        self.includesOffscreen = includesOffscreen
        self.timeout = timeout
    }

    public func validate() throws {
        guard AccessibilityLimits.depths.contains(maximumDepth) else {
            throw AccessibilityError.invalidRequest(
                "the depth is \(AccessibilityLimits.depths.lowerBound) to \(AccessibilityLimits.depths.upperBound)")
        }
        guard AccessibilityLimits.elementCounts.contains(maximumElements) else {
            throw AccessibilityError.invalidRequest(
                "the elements are \(AccessibilityLimits.elementCounts.lowerBound) to "
                    + "\(AccessibilityLimits.elementCounts.upperBound)")
        }
        guard AccessibilityLimits.timeouts.contains(timeout) else {
            throw AccessibilityError.invalidRequest("the timeout is 0.5 to 20 seconds")
        }
        switch (scope, ref) {
        case (.element, let ref?):
            guard AccessibilityElement.isRef(ref) else {
                throw AccessibilityError.invalidRequest("\(ref.debugDescription) is not a ref, such as kqzxw41")
            }
        case (.element, nil):
            throw AccessibilityError.invalidRequest("scope element takes a ref")
        case (_, .some):
            throw AccessibilityError.invalidRequest("a ref goes with scope element")
        case (_, nil):
            break
        }
    }
}

public struct AccessibilityTree: Codable, Hashable, Sendable {
    // The size of the display the boxes are pixels of.
    public var displayWidth: Int
    public var displayHeight: Int
    // The one used: screen when no window had the focus.
    public var scope: AccessibilityScope
    // One flat array in preorder, roots front to back.
    public var elements: [AccessibilityElement]
    public var walked: Int
    public var listed: Int
    public var truncation: AccessibilityTruncation?
    public var elapsed: Milliseconds

    public init(
        displayWidth: Int, displayHeight: Int, scope: AccessibilityScope, elements: [AccessibilityElement],
        walked: Int, listed: Int? = nil, truncation: AccessibilityTruncation? = nil,
        elapsed: Milliseconds = .milliseconds(0)
    ) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.scope = scope
        self.elements = elements
        self.walked = walked
        self.listed = listed ?? elements.count
        self.truncation = truncation
        self.elapsed = elapsed
    }

    // Every string the guest gave, as the host shows the guest's text (ADR-0102).
    public func escaped() -> AccessibilityTree {
        var tree = self
        tree.elements = elements.map { element in
            var element = element
            element.name = GuestText.escaped(element.name)
            element.native = GuestText.escaped(element.native)
            element.identifier = element.identifier.map(GuestText.escaped)
            element.value = element.value.map(GuestText.escaped)
            element.app = element.app.map(GuestText.escaped)
            element.ref = GuestText.escaped(element.ref)
            return element
        }
        return tree
    }

    // A tree read back from a file, held to the shape osmatesd let through at capture, without recursion.
    public func validateOutline() throws {
        guard elements.count <= AccessibilityLimits.elementCounts.upperBound else {
            throw AccessibilityError.invalidTree("\(elements.count) elements")
        }
        var previous: Int?
        for element in elements {
            let allowed = previous.map { 0...min($0 + 1, AccessibilityLimits.depths.upperBound) } ?? 0...0
            guard allowed.contains(element.depth) else {
                throw AccessibilityError.invalidTree("\(element.ref) at depth \(element.depth)")
            }
            if let children = element.children, !(0...AccessibilityLimits.elementCounts.upperBound).contains(children) {
                throw AccessibilityError.invalidTree("\(element.ref) with \(children) children")
            }
            previous = element.depth
        }
    }

    // Checked without recursion: the first element at depth 0, each at most one deeper than the one before.
    public func validate(against request: AccessibilityTreeRequest) throws {
        let widest = AccessibilityLimits.displays
        guard widest.widths.contains(displayWidth), widest.heights.contains(displayHeight) else {
            throw AccessibilityError.invalidTree("a display of \(displayWidth) x \(displayHeight)")
        }
        let scopes: Set<AccessibilityScope> =
            switch request.scope {
            case .focused: [.focused, .screen]
            case .screen: [.screen]
            case .element: [.element]
            }
        guard scopes.contains(scope) else {
            throw AccessibilityError.invalidTree("scope \(scope.rawValue) for \(request.scope.rawValue)")
        }
        guard listed == elements.count, walked >= listed, walked <= request.maximumElements else {
            throw AccessibilityError.invalidTree("\(elements.count) elements, \(listed) listed and \(walked) walked")
        }
        guard truncation != .elements || walked == request.maximumElements else {
            throw AccessibilityError.invalidTree("a cut at \(walked) of \(request.maximumElements) elements")
        }
        guard elapsed.count >= 0, elapsed.duration <= request.timeout + AccessibilityLimits.lateness else {
            throw AccessibilityError.invalidTree("a walk of \(elapsed)")
        }
        var previous: Int?
        var refs = Set<String>()
        let tag = elements.first.map { String($0.ref.prefix(5)) }
        for element in elements {
            try element.validate(displayWidth: displayWidth, displayHeight: displayHeight)
            let allowed = previous.map { 0...($0 + 1) } ?? 0...0
            guard allowed.contains(element.depth), element.depth <= request.maximumDepth else {
                throw AccessibilityError.invalidTree("\(element.ref) at depth \(element.depth)")
            }
            previous = element.depth
            guard refs.insert(element.ref).inserted, element.ref.hasPrefix(tag ?? "") else {
                throw AccessibilityError.invalidTree("ref \(element.ref) of another listing")
            }
        }
    }
}

public struct ElementAction: Codable, Hashable, Sendable {
    public var ref: String
    public var kind: ElementActionKind
    // Only and always for setValue.
    public var value: String?
    public var timeout: Duration

    public init(ref: String, kind: ElementActionKind, value: String? = nil, timeout: Duration = .seconds(5)) {
        self.ref = ref
        self.kind = kind
        self.value = value
        self.timeout = timeout
    }

    public func validate() throws {
        guard AccessibilityElement.isRef(ref) else {
            throw AccessibilityError.invalidRequest("\(ref.debugDescription) is not a ref, such as kqzxw41")
        }
        guard AccessibilityLimits.timeouts.contains(timeout) else {
            throw AccessibilityError.invalidRequest("the timeout is 0.5 to 20 seconds")
        }
        switch (kind, value) {
        case (.setValue, nil):
            throw AccessibilityError.invalidRequest("setting a value takes the value")
        case (.setValue, let value?) where value.utf8.count > AccessibilityLimits.maximumSetValue:
            throw AccessibilityError.invalidRequest(
                "a value is at most \(AccessibilityLimits.maximumSetValue) bytes of UTF-8")
        case (.setValue, _), (_, nil):
            break
        case (_, .some):
            throw AccessibilityError.invalidRequest("only setting a value takes a value")
        }
    }
}

// The pattern an action ran, by UIA's name for it, which AX's calls report too (ADR-0081).
public enum ElementPattern: String, Codable, Hashable, Sendable, CaseIterable {
    case invoke = "Invoke"
    case toggle = "Toggle"
    case selectionItem = "SelectionItem"
    case expandCollapse = "ExpandCollapse"
    case value = "Value"
    case rangeValue = "RangeValue"
    case setFocus = "SetFocus"
    case scrollItem = "ScrollItem"

    // The patterns an action may run: invoke falls back to Toggle, SelectionItem and ExpandCollapse.
    static func allowed(for kind: ElementActionKind) -> Set<ElementPattern> {
        switch kind {
        case .invoke: [.invoke, .toggle, .selectionItem, .expandCollapse]
        case .toggle: [.toggle]
        case .expand, .collapse: [.expandCollapse]
        case .select: [.selectionItem]
        case .setValue: [.value, .rangeValue]
        case .focus: [.setFocus]
        case .scrollIntoView: [.scrollItem]
        }
    }
}

public enum ElementActionEffect: String, Codable, Hashable, Sendable, CaseIterable {
    case changed, unchanged, gone
    // Nothing to compare, as after an invoke, or the call did not return in time.
    case unknown
}

public struct ElementActionResult: Codable, Hashable, Sendable {
    public var pattern: ElementPattern
    // False when the call did not return in time: the action may have happened.
    public var isAnswered: Bool
    public var effect: ElementActionEffect
    // Read again without its children, with the same ref while it is what was listed; nil when gone.
    public var element: AccessibilityElement?

    public init(
        pattern: ElementPattern, isAnswered: Bool = true, effect: ElementActionEffect,
        element: AccessibilityElement? = nil
    ) {
        self.pattern = pattern
        self.isAnswered = isAnswered
        self.effect = effect
        self.element = element
    }

    public func validate(against action: ElementAction) throws {
        guard ElementPattern.allowed(for: action.kind).contains(pattern) else {
            throw AccessibilityError.invalidTree("pattern \(pattern.rawValue) for \(action.kind.rawValue)")
        }
        guard isAnswered || effect == .unknown, effect != .gone || element == nil else {
            throw AccessibilityError.invalidTree("an effect \(effect.rawValue) with that element")
        }
        if let element {
            try element.validate(displayWidth: nil, displayHeight: nil)
            guard element.depth == 0 else { throw AccessibilityError.invalidTree("\(element.ref) at a depth") }
        }
    }
}

public enum AccessibilityError: Error, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    case invalidRequest(String)
    case invalidTree(String)

    // A tree that breaks the protocol is described from what the guest sent (ADR-0102).
    public var text: HostText {
        switch self {
        case .invalidRequest(let reason): "The request for the guest's elements is invalid: \(host: reason)."
        case .invalidTree(let reason): "The guest agent sent elements that break the protocol: \(guest: reason)."
        }
    }

    public var description: String {
        text.description
    }
}

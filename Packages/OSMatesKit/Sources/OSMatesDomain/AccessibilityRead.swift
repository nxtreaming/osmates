import Foundation

// A read of a guest's elements as the machine's worker gives it: every element, the interactive ones, a skeleton, or
// the changes since an earlier read, all made on the host from the tree the guest sent (ADR-0142).

public enum AccessibilityReadMode: String, Codable, Hashable, Sendable, CaseIterable {
    case full, interactive, skeleton
}

public enum AccessibilityReadLimits {
    // A machine's worker keeps its last reads, and a session the ids of its own, this many a machine.
    public static let kept = 8
    // As the guest keeps its refs after the last element request (ADR-0058).
    public static let idle = Duration.seconds(600)
    // The worker asks the guest one level more than a skeleton shows.
    public static let skeletonDepths = 1...99
    public static let defaultSkeletonDepth = 3

    public static func isReadID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 8 && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    public static func randomReadID() -> String {
        String(format: "%08x", UInt32.random(in: .min ... .max))
    }
}

public enum AccessibilityReadRequest: Codable, Hashable, Sendable {
    // The tree request's depth is what the read shows.
    case tree(AccessibilityTreeRequest, mode: AccessibilityReadMode)
    // Read again with the earlier read's request and mode, within `timeout`.
    case changes(since: String, timeout: Duration)

    public var timeout: Duration {
        switch self {
        case .tree(let request, _): request.timeout
        case .changes(_, let timeout): timeout
        }
    }

    public func validate() throws {
        switch self {
        case .tree(let request, let mode):
            try request.validate()
            let depths = AccessibilityReadLimits.skeletonDepths
            guard mode != .skeleton || depths.contains(request.maximumDepth) else {
                throw AccessibilityError.invalidRequest(
                    "a skeleton's depth is \(depths.lowerBound) to \(depths.upperBound)")
            }
        case .changes(let since, let timeout):
            guard AccessibilityReadLimits.isReadID(since) else {
                throw AccessibilityError.invalidRequest(
                    "\(since.debugDescription) is not a read id, 8 lowercase hexadecimal digits such as 3f9a0c21")
            }
            guard AccessibilityLimits.timeouts.contains(timeout) else {
                throw AccessibilityError.invalidRequest("the timeout is 0.5 to 20 seconds")
            }
        }
    }

    // What a surface was given, nil for what it was not, so that MCP and the command line hold one rule set.
    public static func make(
        scope: AccessibilityScope?, ref: String?, depth: Int?, elements: Int?, offscreen: Bool?,
        mode: AccessibilityReadMode?, since: String?, timeout: Duration
    ) throws -> AccessibilityReadRequest {
        let read: AccessibilityReadRequest
        if let since {
            let given = [
                ("scope", scope != nil), ("ref", ref != nil), ("depth", depth != nil), ("elements", elements != nil),
                ("offscreen", offscreen != nil), ("mode", mode != nil),
            ].filter(\.1).map(\.0)
            guard given.isEmpty else {
                throw AccessibilityError.invalidRequest(
                    "since reads again with that read's scope, ref, depth, elements, offscreen and mode, so it takes "
                        + "no \(given.joined(separator: ", "))")
            }
            read = .changes(since: since, timeout: timeout)
        } else {
            let mode = mode ?? .full
            let request = AccessibilityTreeRequest(
                scope: scope ?? .focused, ref: ref,
                maximumDepth: depth
                    ?? (mode == .skeleton
                        ? AccessibilityReadLimits.defaultSkeletonDepth : AccessibilityLimits.defaultDepth),
                maximumElements: elements ?? AccessibilityLimits.defaultElements, includesOffscreen: offscreen ?? false,
                timeout: timeout)
            read = .tree(request, mode: mode)
        }
        try read.validate()
        return read
    }
}

public struct AccessibilityRead: Codable, Hashable, Sendable {
    public var id: String
    public var mode: AccessibilityReadMode
    // Exactly one: the tree in the read's mode, or the changes since an earlier read.
    public var tree: AccessibilityTree?
    public var changes: AccessibilityChanges?

    public init(id: String, mode: AccessibilityReadMode, tree: AccessibilityTree) {
        self.id = id
        self.mode = mode
        self.tree = tree
    }

    public init(id: String, mode: AccessibilityReadMode, changes: AccessibilityChanges) {
        self.id = id
        self.mode = mode
        self.changes = changes
    }

    public var isWellFormed: Bool {
        AccessibilityReadLimits.isReadID(id) && (tree == nil) != (changes == nil)
    }

    public var displayWidth: Int { tree?.displayWidth ?? changes?.displayWidth ?? 0 }
    public var displayHeight: Int { tree?.displayHeight ?? changes?.displayHeight ?? 0 }
}

// What changed since an earlier read, in the new read's mode.
public struct AccessibilityChanges: Codable, Hashable, Sendable {
    public var since: String
    // The new read's display, scope and counts.
    public var displayWidth: Int
    public var displayHeight: Int
    public var scope: AccessibilityScope
    public var walked: Int
    public var listed: Int
    public var elapsed: Milliseconds
    public var truncation: AccessibilityTruncation?
    // Past either read's cut, elements may show as added or removed.
    public var sinceTruncation: AccessibilityTruncation?
    // Added and changed elements in the new read's preorder, at their depths in it.
    public var entries: [AccessibilityChange]
    // The top of each subtree that went, with the ref its reader holds.
    public var removed: [AccessibilityRemoval]
    public var unchanged: Int

    public init(
        since: String, displayWidth: Int, displayHeight: Int, scope: AccessibilityScope, walked: Int, listed: Int,
        elapsed: Milliseconds, truncation: AccessibilityTruncation? = nil,
        sinceTruncation: AccessibilityTruncation? = nil, entries: [AccessibilityChange] = [],
        removed: [AccessibilityRemoval] = [], unchanged: Int = 0
    ) {
        self.since = since
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.scope = scope
        self.walked = walked
        self.listed = listed
        self.elapsed = elapsed
        self.truncation = truncation
        self.sinceTruncation = sinceTruncation
        self.entries = entries
        self.removed = removed
        self.unchanged = unchanged
    }

    public var added: Int { entries.count { $0.change == .added } }
    public var changed: Int { entries.count { $0.change == .changed } }
    public var removedElements: Int { removed.reduce(0) { $0 + 1 + $1.inside } }
}

public struct AccessibilityChange: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case added, changed
    }

    // As it is now, with its new ref.
    public var element: AccessibilityElement
    public var change: Kind
    // A changed element's fields that differ, and what they held; a field absent before is named and left out.
    public var fields: [AccessibilityField]
    public var before: AccessibilityFieldValues?

    public init(
        element: AccessibilityElement, change: Kind, fields: [AccessibilityField] = [],
        before: AccessibilityFieldValues? = nil
    ) {
        self.element = element
        self.change = change
        self.fields = fields
        self.before = before
    }
}

public struct AccessibilityRemoval: Codable, Hashable, Sendable {
    public var element: AccessibilityElement
    public var inside: Int

    public init(element: AccessibilityElement, inside: Int) {
        self.element = element
        self.inside = inside
    }
}

// What may change while an element keeps its identity: role, native type, name and id, and its app on a root.
public enum AccessibilityField: String, Codable, Hashable, Sendable, CaseIterable {
    case value, valueCut, box, states, actions, app, cut, children
}

public struct AccessibilityFieldValues: Codable, Hashable, Sendable {
    public var value: String?
    public var valueCut: Bool?
    public var box: ElementBox?
    public var states: [AccessibilityState]?
    public var actions: [ElementActionKind]?
    public var app: String?
    public var cut: Bool?
    public var children: Int?

    public init() {}

    init(_ fields: [AccessibilityField], of element: AccessibilityElement) {
        for field in fields {
            switch field {
            case .value: value = element.value
            case .valueCut: valueCut = element.isValueCut
            case .box: box = element.box
            case .states: states = element.states
            case .actions: actions = element.actions
            case .app: app = element.app
            case .cut: cut = element.isCut
            case .children: children = element.children
            }
        }
    }
}

extension AccessibilityElement {
    // An action that operates a control; focus and scrollIntoView alone mark panes that take the focus and texts in
    // scroll areas.
    public var isInteractive: Bool {
        depth == 0 || states.contains(.focused) || actions.contains { ElementActionKind.operating.contains($0) }
    }

    func differs(from earlier: AccessibilityElement, isRoot: Bool) -> [AccessibilityField] {
        AccessibilityField.allCases.filter { field in
            switch field {
            case .value: value != earlier.value
            case .valueCut: isValueCut != earlier.isValueCut
            case .box: box != earlier.box
            case .states: states != earlier.states
            case .actions: actions != earlier.actions
            case .app: !isRoot && app != earlier.app
            case .cut: isCut != earlier.isCut
            case .children: children != earlier.children
            }
        }
    }

    // What keeps a guest's ref valid, and the id; the app tells roots apart.
    struct Identity: Hashable {
        var role: AccessibilityRole
        var native: String
        var name: String
        var identifier: String
        var app: String?
    }

    func identity(isRoot: Bool) -> Identity {
        Identity(role: role, native: native, name: name, identifier: identifier ?? "", app: isRoot ? app ?? "" : nil)
    }
}

extension ElementActionKind {
    public static let operating: Set<ElementActionKind> = [.invoke, .toggle, .expand, .collapse, .select, .setValue]
}

// Each element's parent, children and subtree size, in one pass with a stack.
struct AccessibilityOutlineIndex {
    var parents: [Int?]
    var children: [[Int]]
    var roots: [Int]
    var sizes: [Int]

    init(_ elements: [AccessibilityElement]) {
        parents = Array(repeating: nil, count: elements.count)
        children = Array(repeating: [], count: elements.count)
        roots = []
        var stack: [Int] = []
        for (index, element) in elements.enumerated() {
            while let top = stack.last, elements[top].depth >= element.depth {
                stack.removeLast()
            }
            if let top = stack.last {
                parents[index] = top
                children[top].append(index)
            } else {
                roots.append(index)
            }
            stack.append(index)
        }
        sizes = Array(repeating: 1, count: elements.count)
        for index in elements.indices.reversed() {
            if let parent = parents[index] {
                sizes[parent] += sizes[index]
            }
        }
    }
}

extension AccessibilityTree {
    // Roots, the focused element and the elements an action operates, a disabled one too; each at its count of kept
    // ancestors, as the walk moves the children of an unlisted container up.
    public func interactive() -> AccessibilityTree {
        var shown: [AccessibilityElement] = []
        var stack: [(depth: Int, isKept: Bool)] = []
        var keptAbove = 0
        for element in elements {
            while let top = stack.last, top.depth >= element.depth {
                stack.removeLast()
                keptAbove -= top.isKept ? 1 : 0
            }
            let isKept = element.isInteractive
            if isKept {
                var kept = element
                kept.depth = keptAbove
                shown.append(kept)
                keptAbove += 1
            }
            stack.append((element.depth, isKept))
        }
        return projected(shown, truncation: truncation)
    }

    // Of a tree the guest read one level deeper than `depth`: the elements to `depth`, each with its count of listed
    // children. The depth cut is the skeleton's own; an element whose children were being walked when the walk stopped
    // keeps its count so far and is cut, and one the guest did not walk under has no count.
    public func skeleton(depth: Int) -> AccessibilityTree {
        let index = AccessibilityOutlineIndex(elements)
        var open = Set<Int>()
        if truncation == .elements || truncation == .time || truncation == .size, !elements.isEmpty {
            // The last element too: the walk may have stopped on its first child, or after it as a leaf, which the
            // host cannot tell apart.
            var next: Int? = elements.count - 1
            while let at = next {
                open.insert(at)
                next = index.parents[at]
            }
        }
        var shown: [AccessibilityElement] = []
        for (at, var element) in elements.enumerated() where element.depth <= depth {
            let count = index.children[at].count
            if element.isCut && count == 0 {
                element.children = nil
            } else {
                element.children = count
                element.isCut = element.isCut || open.contains(at)
            }
            shown.append(element)
        }
        return projected(shown, truncation: truncation == .depth ? nil : truncation)
    }

    private func projected(_ shown: [AccessibilityElement], truncation: AccessibilityTruncation?) -> AccessibilityTree {
        AccessibilityTree(
            displayWidth: displayWidth, displayHeight: displayHeight, scope: scope, elements: shown, walked: walked,
            listed: shown.count, truncation: truncation, elapsed: elapsed)
    }

    // This read, in its mode, against an earlier one in the same mode.
    public func compared(with earlier: AccessibilityTree, since: String) -> AccessibilityComparison {
        AccessibilityComparison(earlier: earlier, now: self, since: since)
    }
}

// Two reads in one mode: elements pair by identity among the children of a pair, the k-th of a key with the k-th, so
// that windows that change order are no change. One pass, without recursion.
public struct AccessibilityComparison: Sendable {
    public var changes: AccessibilityChanges
    // The new read's elements with the refs its reader holds: an unchanged element's earlier ref.
    public var held: [AccessibilityElement]
    // The earlier ref of every paired element whose ref is new, for the pointer.
    public var earlierRefs: [String: String]

    init(earlier: AccessibilityTree, now: AccessibilityTree, since: String) {
        let base = earlier.elements
        let new = now.elements
        let baseIndex = AccessibilityOutlineIndex(base)
        let newIndex = AccessibilityOutlineIndex(new)
        var pairOf = [Int?](repeating: nil, count: new.count)
        var paired = [Bool](repeating: false, count: base.count)
        var work: [(base: [Int], new: [Int], isRoot: Bool)] = [(baseIndex.roots, newIndex.roots, true)]
        while let (earlierGroup, newGroup, isRoot) = work.popLast() {
            var waiting: [AccessibilityElement.Identity: [Int]] = [:]
            for at in earlierGroup {
                waiting[base[at].identity(isRoot: isRoot), default: []].append(at)
            }
            var taken: [AccessibilityElement.Identity: Int] = [:]
            for at in newGroup {
                let key = new[at].identity(isRoot: isRoot)
                let next = taken[key, default: 0]
                guard let candidates = waiting[key], next < candidates.count else { continue }
                taken[key] = next + 1
                let match = candidates[next]
                pairOf[at] = match
                paired[match] = true
                work.append((baseIndex.children[match], newIndex.children[at], false))
            }
        }
        var entries: [AccessibilityChange] = []
        var held = new
        var earlierRefs: [String: String] = [:]
        var unchanged = 0
        var addedUntil = 0
        for (at, element) in new.enumerated() {
            guard at >= addedUntil else {
                entries.append(AccessibilityChange(element: element, change: .added))
                continue
            }
            guard let match = pairOf[at] else {
                addedUntil = at + newIndex.sizes[at]
                entries.append(AccessibilityChange(element: element, change: .added))
                continue
            }
            let before = base[match]
            if before.ref != element.ref {
                earlierRefs[before.ref] = element.ref
            }
            let fields = element.differs(from: before, isRoot: newIndex.parents[at] == nil)
            if fields.isEmpty {
                unchanged += 1
                held[at].ref = before.ref
            } else {
                entries.append(
                    AccessibilityChange(
                        element: element, change: .changed, fields: fields,
                        before: AccessibilityFieldValues(fields, of: before)))
            }
        }
        var removed: [AccessibilityRemoval] = []
        var removedUntil = 0
        for (at, element) in base.enumerated() where at >= removedUntil && !paired[at] {
            removedUntil = at + baseIndex.sizes[at]
            removed.append(AccessibilityRemoval(element: element, inside: baseIndex.sizes[at] - 1))
        }
        changes = AccessibilityChanges(
            since: since, displayWidth: now.displayWidth, displayHeight: now.displayHeight, scope: now.scope,
            walked: now.walked, listed: now.listed, elapsed: now.elapsed, truncation: now.truncation,
            sinceTruncation: earlier.truncation, entries: entries, removed: removed, unchanged: unchanged)
        self.held = held
        self.earlierRefs = earlierRefs
    }
}

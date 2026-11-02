import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesApplication

// The reads a machine's worker keeps, and how a read with `since` compares with one (ADR-0142).
@Suite struct AccessibilityReadsTests {
    static let start = SuspendingClock.now

    static func element(
        _ ref: String, _ depth: Int, _ role: AccessibilityRole, _ name: String, value: String? = nil,
        actions: [ElementActionKind] = [], app: String? = nil
    ) -> AccessibilityElement {
        AccessibilityElement(
            ref: ref, depth: depth, role: role, native: role.rawValue, name: name, value: value,
            box: ElementBox(x: 10, y: 10 + depth * 40, width: 400, height: 30), actions: actions, app: app)
    }

    // Each read lists its elements with new refs, as the guest does.
    static func tree(_ tag: String, search: String = "", width: Int = 2880, extra: Bool = false) -> AccessibilityTree {
        var elements = [
            element("\(tag)1", 0, .window, "Settings", app: "ApplicationFrameHost.exe"),
            element("\(tag)2", 1, .group, "Navigation"),
            element("\(tag)3", 2, .listitem, "System", actions: [.select]),
            element("\(tag)4", 3, .text, "Display"),
            element("\(tag)5", 1, .textbox, "Search box", value: search, actions: [.setValue]),
        ]
        if extra {
            elements.append(element("\(tag)6", 1, .button, "Apply", actions: [.invoke]))
        }
        return AccessibilityTree(
            displayWidth: width, displayHeight: 1800, scope: .focused, elements: elements, walked: elements.count)
    }

    // Ids in turn, so a test knows them.
    final class IDs: Sendable {
        let left: Mutex<[String]>

        init(_ ids: [String]) {
            left = Mutex(ids)
        }

        func next() -> String {
            left.withLock { $0.isEmpty ? AccessibilityReadLimits.randomReadID() : $0.removeFirst() }
        }
    }

    static func ids(_ ids: [String]) -> @Sendable () -> String {
        let ids = IDs(ids)
        return { ids.next() }
    }

    static func read(
        _ reads: inout AccessibilityReads, _ request: AccessibilityReadRequest, _ tree: AccessibilityTree,
        at time: Duration = .zero
    ) throws -> AccessibilityReads.Finished {
        let pending = try reads.begin(request, now: start + time)
        return try reads.finish(pending, tree: tree, now: start + time)
    }

    static let full = AccessibilityReadRequest.tree(AccessibilityTreeRequest(), mode: .full)

    static func since(_ id: String) -> AccessibilityReadRequest {
        .changes(since: id, timeout: .seconds(5))
    }

    @Test func keepsTheLastEightReads() throws {
        var reads = AccessibilityReads(makeID: Self.ids((0..<10).map { String(format: "0000000%x", $0) }))

        for index in 0..<10 {
            _ = try Self.read(&reads, Self.full, Self.tree("aaaa" + String(UnicodeScalar(97 + index)!)))
        }

        #expect(reads.ids == (2..<10).map { String(format: "0000000%x", $0) })
        #expect(throws: ServiceError.noSuchElementRead("00000001")) {
            try reads.begin(Self.since("00000001"), now: Self.start)
        }
        _ = try reads.begin(Self.since("00000002"), now: Self.start)
    }

    @Test func forgetsThemAfterTenIdleMinutes() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        // An action is an element request too.
        reads.touch(now: Self.start + .seconds(590))
        _ = try reads.begin(Self.since("0000000a"), now: Self.start + .seconds(1100))

        reads.touch(now: Self.start + .seconds(1700))

        #expect(reads.ids.isEmpty)
        #expect(throws: ServiceError.noSuchElementRead("0000000a")) {
            try reads.begin(Self.since("0000000a"), now: Self.start + .seconds(1701))
        }
    }

    @Test func aResetDropsEveryRead() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))

        reads.reset()

        #expect(reads.ids.isEmpty)
        #expect(throws: ServiceError.noSuchElementRead("0000000a")) {
            try reads.begin(Self.since("0000000a"), now: Self.start)
        }
    }

    @Test func changesReadAgainWithTheBasesRequest() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b"]))
        let asked = AccessibilityTreeRequest(
            scope: .screen, maximumDepth: 4, maximumElements: 900, includesOffscreen: true)
        _ = try Self.read(&reads, .tree(asked, mode: .skeleton), Self.tree("aaaaa"))

        let pending = try reads.begin(.changes(since: "0000000a", timeout: .seconds(9)), now: Self.start)

        var expected = asked
        expected.maximumDepth = 5
        expected.timeout = .seconds(9)
        #expect(pending.request == expected, "the skeleton's one level more, and the given timeout")
        let finished = try reads.finish(pending, tree: Self.tree("bbbbb", extra: true), now: Self.start)
        #expect(finished.read.mode == .skeleton && finished.read.id == "0000000b")
        let changes = try #require(finished.read.changes)
        #expect(changes.since == "0000000a" && finished.read.tree == nil)
        #expect(
            changes.entries.map(\.element.ref) == ["bbbbb1", "bbbbb6"], "the window's count of children, the button")
        #expect(changes.entries.first?.fields == [.children] && changes.entries.first?.before?.children == 2)
    }

    @Test func aChangesReadIsKeptForTheNext() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b", "0000000c"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        _ = try Self.read(&reads, Self.since("0000000a"), Self.tree("bbbbb", search: "display"))

        let next = try Self.read(&reads, Self.since("0000000b"), Self.tree("ccccc", search: "display"))

        let changes = try #require(next.read.changes)
        #expect(changes.entries.isEmpty && changes.removed.isEmpty && changes.unchanged == 5)
        #expect(reads.ids == ["0000000a", "0000000b", "0000000c"])
    }

    @Test func removedElementsCarryTheRefsTheReaderHolds() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b", "0000000c"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        let changed = try Self.read(&reads, Self.since("0000000a"), Self.tree("bbbbb", search: "display"))
        #expect(changed.read.changes?.entries.map(\.element.ref) == ["bbbbb5"])

        var without = Self.tree("ccccc", search: "display")
        without.elements.removeSubrange(1...3)
        let removed = try Self.read(&reads, Self.since("0000000b"), without)

        let changes = try #require(removed.read.changes)
        #expect(
            changes.removed.map(\.element.ref) == ["aaaaa2"], "unchanged since the first read, its ref is the first's")
        #expect(changes.removed.first?.inside == 2)
        #expect(removed.earlierRefs["bbbbb5"] == "ccccc5", "the changed element's ref is the one the second read gave")
        #expect(removed.earlierRefs["aaaaa1"] == "ccccc1")
    }

    @Test func aRegionsChangesCarryItsNewRef() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b"]))
        let region = AccessibilityTreeRequest(scope: .element, ref: "zzzzz9")
        var first = Self.tree("aaaaa")
        first.scope = .element
        _ = try Self.read(&reads, .tree(region, mode: .full), first)
        var second = Self.tree("bbbbb")
        second.scope = .element

        let pending = try reads.begin(Self.since("0000000a"), now: Self.start)
        #expect(pending.request.ref == "aaaaa1", "the ref the guest gave the region's element in the read named")
        _ = try reads.finish(pending, tree: second, now: Self.start)

        #expect(try reads.begin(Self.since("0000000b"), now: Self.start).request.ref == "bbbbb1")
    }

    @Test func aBaseDroppedDuringTheWalkStillCompares() throws {
        var reads = AccessibilityReads(makeID: Self.ids((0..<10).map { String(format: "0000000%x", $0) }))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        let pending = try reads.begin(Self.since("00000000"), now: Self.start)
        for index in 1...8 {
            _ = try Self.read(&reads, Self.full, Self.tree("aaaa" + String(UnicodeScalar(98 + index)!)))
        }
        #expect(!reads.ids.contains("00000000"))

        let finished = try reads.finish(pending, tree: Self.tree("bbbbb", search: "display"), now: Self.start)

        #expect(finished.read.changes?.entries.map(\.element.ref) == ["bbbbb5"])
        #expect(reads.ids.last == finished.read.id)
    }

    @Test func aResetDuringTheWalkKeepsNothing() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        let pending = try reads.begin(Self.since("0000000a"), now: Self.start)

        reads.reset()
        let finished = try reads.finish(pending, tree: Self.tree("bbbbb"), now: Self.start)

        #expect(finished.read.changes?.unchanged == 5, "the read is answered")
        #expect(reads.ids.isEmpty, "and not kept, as a new epoch began meanwhile")
    }

    @Test func aDisplayOfAnotherSizeEndsTheComparison() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        _ = try Self.read(&reads, Self.full, Self.tree("bbbbb"))

        #expect(throws: ServiceError.noSuchElementRead("0000000a")) {
            try Self.read(&reads, Self.since("0000000a"), Self.tree("ccccc", width: 2560))
        }
        #expect(reads.ids.isEmpty)
    }

    @Test func aReadAtTheNewSizeOutlivesAStaleComparison() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b", "0000000c"]))
        _ = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        _ = try Self.read(&reads, Self.full, Self.tree("bbbbb", width: 2560))

        #expect(throws: ServiceError.noSuchElementRead("0000000a")) {
            try Self.read(&reads, Self.since("0000000a"), Self.tree("ccccc", width: 2560))
        }

        #expect(reads.ids == ["0000000b"])
        let next = try Self.read(&reads, Self.since("0000000b"), Self.tree("ddddd", width: 2560))
        #expect(next.read.changes?.unchanged == 5)
    }

    @Test func aGoneBaseIsNoSuchElementRead() {
        var reads = AccessibilityReads()

        #expect(throws: ServiceError.noSuchElementRead("3f9a0c21")) {
            try reads.begin(Self.since("3f9a0c21"), now: Self.start)
        }
    }

    @Test func idsAreEightHexAndUniqueAmongTheKept() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000a", "0000000a", "0000000b"]))
        let first = try Self.read(&reads, Self.full, Self.tree("aaaaa"))
        let second = try Self.read(&reads, Self.full, Self.tree("bbbbb"))
        #expect(first.read.id == "0000000a" && second.read.id == "0000000b")

        var random = AccessibilityReads()
        for tag in ["ccccc", "ddddd", "eeeee"] {
            let id = try Self.read(&random, Self.full, Self.tree(tag)).read.id
            #expect(AccessibilityReadLimits.isReadID(id), "\(id)")
        }
        #expect(Set(random.ids).count == 3)
    }

    @Test func eachModeKeepsItsProjection() throws {
        var reads = AccessibilityReads(makeID: Self.ids(["0000000a", "0000000b", "0000000c"]))

        let interactive = try Self.read(
            &reads, .tree(AccessibilityTreeRequest(), mode: .interactive), Self.tree("aaaaa"))
        let skeleton = try Self.read(
            &reads, .tree(AccessibilityTreeRequest(maximumDepth: 1), mode: .skeleton), Self.tree("bbbbb"))

        #expect(interactive.read.tree?.elements.map(\.ref) == ["aaaaa1", "aaaaa3", "aaaaa5"])
        #expect(skeleton.read.tree?.elements.map(\.ref) == ["bbbbb1", "bbbbb2", "bbbbb5"])
        #expect(skeleton.read.tree?.elements.map(\.children) == [2, 1, 0])
        let again = try Self.read(&reads, Self.since("0000000a"), Self.tree("ccccc"))
        #expect(again.read.mode == .interactive && again.read.changes?.unchanged == 3)
    }
}

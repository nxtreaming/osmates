import Foundation
import OSMatesDomain
import Testing

// A program's request in the guest as the agent relays it, and what osmatesd keeps and says of it (ADR-0131).
struct GuestHostCallTests {
    static let id = "0123456789abcdef0123456789ABCDEF"

    static func call(
        id: String = GuestHostCallTests.id, action: String = "snapshot", name: String? = "before-tests",
        memory: Bool? = false, snapshot: String? = nil, account: String = "root", accountID: String = "0"
    ) throws -> GuestHostCall {
        try GuestHostCall(
            wireID: id, action: action, name: name, memory: memory, snapshot: snapshot, account: account,
            accountID: accountID, processID: 4120, image: "agent-tool", isAdministrator: true)
    }

    @Test func takesWireValuesInShape() throws {
        let call = try Self.call()
        #expect(call.id.rawValue == Self.id.lowercased())
        #expect(call.action == .snapshot(name: "before-tests", memory: false))
        #expect(call.caller.process == "agent-tool (4120)")
        #expect(try Self.call(action: "status", name: nil, memory: nil).action == .status)
        #expect(try Self.call(action: "list", name: nil, memory: nil).action == .list)
        #expect(try Self.call(action: "restart", name: nil, memory: nil).action == .restart)
        #expect(
            try Self.call(action: "revert", name: nil, memory: nil, snapshot: "t1").action == .revert(snapshot: "t1"))
        #expect(try Self.call(name: nil, memory: true).action == .snapshot(name: nil, memory: true))
        #expect(try Self.call(name: String(repeating: "é", count: 100)).action.verb == "snapshot")
        #expect(try Self.call(account: String(repeating: "a", count: 256)).caller.account.utf8.count == 256)
    }

    @Test func refusesWireValuesOutOfShape() {
        #expect(throws: GuestHostCallError.self) { try Self.call(id: "0123") }
        #expect(throws: GuestHostCallError.self) { try Self.call(id: String(repeating: "g", count: 32)) }
        #expect(throws: GuestHostCallError.self) { try Self.call(id: String(repeating: "0", count: 33)) }
        // 32 bytes of UTF-8 with a fullwidth 0.
        #expect(throws: GuestHostCallError.self) { try Self.call(id: String(repeating: "0", count: 29) + "\u{FF10}") }
        #expect(throws: GuestHostCallError.self) { try Self.call(action: "shutdown") }
        #expect(throws: GuestHostCallError.self) { try Self.call(name: String(repeating: "a", count: 101)) }
        // One Character of 50,001 scalars.
        let marked = "a" + String(repeating: "\u{301}", count: 50_000)
        #expect(marked.count == 1)
        #expect(throws: GuestHostCallError.self) { try Self.call(name: marked) }
        #expect(throws: GuestHostCallError.self) {
            try Self.call(
                action: "revert", name: nil, memory: nil, snapshot: "a" + String(repeating: "\u{301}", count: 100))
        }
        #expect(throws: GuestHostCallError.self) { try Self.call(name: "") }
        #expect(throws: GuestHostCallError.self) { try Self.call(name: "a\u{7}b") }
        #expect(throws: GuestHostCallError.self) { try Self.call(name: "a\u{202E}b") }
        #expect(throws: GuestHostCallError.self) { try Self.call(name: "a\u{E0041}") }
        #expect(throws: GuestHostCallError.self) { try Self.call(account: String(repeating: "a", count: 257)) }
        #expect(throws: GuestHostCallError.self) { try Self.call(accountID: String(repeating: "1", count: 257)) }
        #expect(throws: GuestHostCallError.self) { try Self.call(action: "status", name: nil, memory: false) }
        #expect(throws: GuestHostCallError.self) { try Self.call(action: "revert", name: nil, memory: nil) }
        #expect(throws: GuestHostCallError.self) { try Self.call(action: "revert", memory: nil, snapshot: "t1") }
        #expect(throws: GuestHostCallError.self) { try Self.call(snapshot: "t1") }
    }

    @Test func escapesTheAccount() throws {
        let call = try Self.call(account: "ro\u{1B}[31mot\u{202E}")
        #expect(!call.caller.account.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        #expect(call.caller.account.hasPrefix("ro"))
        let long = GuestCaller(
            account: String(repeating: "\u{1}", count: 256), accountID: "0", processID: 1, image: "",
            isAdministrator: true)
        #expect(long.account.utf8.count <= GuestCaller.maximumBytes)
        #expect(long.process == "process 1")
    }

    @Test func aGuestNameStaysWithin100CharactersWithA256ByteAccount() {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let name = SnapshotRecord.guestName(account: String(repeating: "a", count: 256), at: date)
        #expect(name.count == SnapshotRecord.maximumNameLength)
        #expect(name.hasPrefix("Asked by aaa") && name.contains("…, 20"))
        #expect(throws: Never.self) { try SnapshotRecord.validate(name: name) }
        #expect(SnapshotRecord.guestName(account: "root", at: date).hasPrefix("Asked by root, 2026-"))
    }

    @Test func findsOnlyTheGuestsSnapshots() throws {
        let hardware = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
        let person = SnapshotRecord(name: "t1", includesMemory: false, hardware: hardware)
        let guest = SnapshotRecord(
            name: "t1", includesMemory: false, origin: .guest(account: "root"), hardware: hardware)
        let saved = SnapshotRecord(
            name: "Before", includesMemory: false, origin: .beforeGuestRevert(target: "t1"), hardware: hardware)
        let all = [person, guest, saved]
        #expect(all.takenByGuest == [guest])
        #expect(try all.takenByGuest.find("t1") == guest)
        #expect(throws: SnapshotError.noSuchSnapshot(person.id.uuidString)) {
            try all.takenByGuest.find(person.id.uuidString)
        }
        #expect(SnapshotOrigin.guest(account: "root").isAutomatic)
        #expect(SnapshotOrigin.beforeGuestRevert(target: "t1").automaticName?.contains("t1") == true)
    }
}

struct GuestNoticeTests {
    static let revert = GuestNotice.Revert(
        snapshot: UUID(uuidString: "6F1C0000-0000-0000-0000-000000000001"), name: "before-tests",
        takenAt: Date(timeIntervalSince1970: 1_790_000_000), includesMemory: true,
        at: Date(timeIntervalSince1970: 1_790_000_900), by: .guest, booted: false)

    @Test func offStripsNamesIdsAndWho() {
        let notice = GuestNotice().reverted(Self.revert).restarted(at: Date(timeIntervalSince1970: 1_790_001_000))
        let stripped = notice.forGuest(allowed: false)
        #expect(stripped.sequence == 2)
        #expect(stripped.revert?.snapshot == nil && stripped.revert?.name == nil && stripped.revert?.takenAt == nil)
        #expect(stripped.revert?.by == nil && stripped.restart == nil)
        #expect(stripped.revert?.at == Self.revert.at && stripped.revert?.includesMemory == true)
        #expect(stripped.revert?.booted == false)
        #expect(notice.forGuest(allowed: true) == notice)
        let lines = stripped.lines(allowed: false)
        #expect(lines.first == "OSMates does not let programs in this machine ask for snapshots.")
        #expect(!lines.joined().contains("before-tests"))
    }

    @Test func everyRevertAndRestartRaisesTheSequence() {
        let notice = GuestNotice()
        #expect(notice.reverted(Self.revert).sequence == 1)
        #expect(notice.reverted(Self.revert).restarted(at: .now).sequence == 2)
        let booted = notice.reverted(Self.revert).booted(because: "the host's build changed")
        #expect(booted.sequence == 1 && booted.revert?.booted == true)
        #expect(booted.revert?.reason == "the host's build changed")
    }

    @Test func saysWhatItWasRevertedTo() {
        let notice = GuestNotice().reverted(Self.revert)
        let lines = notice.lines(allowed: true)
        #expect(lines[0] == "OSMates lets programs in this machine ask for snapshots, reverts and restarts.")
        #expect(lines[1].hasPrefix("Reverted to before-tests (6f1c…), taken "))
        #expect(lines[1].contains("memory and disk") && lines[1].hasSuffix("by a program in this machine."))
        #expect(notice.message == lines[1])
    }
}

struct GuestCallRateTests {
    @Test func tenCallsThenRefusedAndOneBackAfterSixSeconds() {
        let start = ContinuousClock.now
        var rate = GuestCallRate(at: start)
        for _ in 0..<10 {
            #expect(rate.take(at: start) == nil)
        }
        #expect(rate.take(at: start + .seconds(1)) == .seconds(5), "the retry time")
        #expect(rate.take(at: start + .seconds(6)) == nil, "one back")
        #expect(rate.take(at: start + .seconds(6)) != nil)
        #expect(rate.take(at: start + .seconds(60)) == nil, "the bucket fills again")
    }

    @Test func oneSummaryAMinute() {
        let start = ContinuousClock.now
        var rate = GuestCallRate(at: start)
        for _ in 0..<12 {
            _ = rate.take(at: start)
        }
        #expect(rate.summary(at: start + .seconds(59)) == nil)
        #expect(rate.summary(at: start + .seconds(60)) == 2)
        #expect(rate.summary(at: start + .seconds(120)) == nil, "nothing new to say")
    }
}

struct GuestSnapshotRoomTests {
    @Test func refusedWhenFreeLessAllocatedIsUnderTheFloor() throws {
        let floor = HostRoom.toRun
        let room = GuestSnapshotRoom(free: floor + (28 << 30) - 1, allocated: 28 << 30)
        let refusal = try #require(room.refusal(of: "dev"))
        #expect(refusal.contains("needs room for dev's disk as it is now (28 GiB)"))
        #expect(refusal.contains("The Mac has "))
        #expect(GuestSnapshotRoom(free: floor + (28 << 30), allocated: 28 << 30).refusal(of: "dev") == nil)
    }

    @Test func memoryAddsTheMemoryFile() throws {
        let memory = SavedStateFiles.spaceNeeded(forMemory: 8 << 30)
        let room = GuestSnapshotRoom(free: HostRoom.toRun + (10 << 30), allocated: 2 << 30, memory: memory)
        let refusal = try #require(room.refusal(of: "dev"))
        #expect(refusal.contains("and its memory (9 GiB)"))
        #expect(GuestSnapshotRoom(free: HostRoom.toRun + (10 << 30), allocated: 2 << 30).refusal(of: "dev") == nil)
    }
}

import Foundation
import OSMatesDomain
import Testing

@Suite struct LeaseBookTests {
    let machine = VirtualMachineID()
    let start = Date(timeIntervalSince1970: 2_000_000_000)
    let first = LeaseHolder(
        session: .process(MachineOwner(processIdentifier: 10, startedAt: Date(timeIntervalSince1970: 100))),
        clientKey: "claude",
        name: "claude-code", displayName: "“claude-code” by Anthropic PBC")
    let second = LeaseHolder(
        session: .process(MachineOwner(processIdentifier: 20, startedAt: Date(timeIntervalSince1970: 200))),
        clientKey: "codex",
        name: "codex", displayName: "“codex” by OpenAI OpCo, LLC")

    func minutes(_ count: Double) -> Date {
        start.addingTimeInterval(count * 60)
    }

    @Test func acquiresAFreeMachine() throws {
        var book = LeaseBook()
        let lease = try book.acquire(machine, by: first, at: start)
        #expect(lease == .taken(MachineLease(machine: machine, holder: first, acquiredAt: start)))
        #expect(lease.lease.expiresAt == minutes(30))
    }

    @Test func refusesAnotherSessionNamingTheHolder() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        #expect(throws: LeaseError.held(MachineLease(machine: machine, holder: first, acquiredAt: start))) {
            try book.acquire(machine, by: second, at: minutes(1))
        }
    }

    @Test func theHoldersCallsRenewIt() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        book.renew(machine, by: first.session, at: minutes(20))
        let renewed = try book.acquire(machine, by: first, at: minutes(40))
        #expect(renewed.lease.expiresAt == minutes(70))
        _ = try book.acquire(machine, by: first, minutes: 5, at: minutes(41))
        #expect(book.lease(of: machine)?.expiresAt == minutes(46))
    }

    @Test func itExpires() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let early = book.expire(at: minutes(29))
        let due = book.expire(at: minutes(30))
        let next = try book.acquire(machine, by: second, at: minutes(30))
        #expect(early.isEmpty)
        #expect(due.map(\.holder) == [first])
        #expect(next.lease.holder == second)
    }

    @Test func thePersonPausesIt() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let pausing = book.pause(machine, at: minutes(2))
        let again = book.pause(machine, at: minutes(3))
        // A paused lease waits for the person, however long.
        let expired = book.expire(at: minutes(600))
        let paused = try #require(pausing)
        #expect(paused.pausedSince == minutes(2))
        #expect(again == nil)
        #expect(expired.isEmpty)
        #expect(throws: LeaseError.held(paused)) { try book.acquire(machine, by: second, at: minutes(600)) }
    }

    // The supervisor pauses a lease whose worker saw the person's input within 30 seconds.
    @Test func aLeaseStartsPausedAfterRecentInput() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let paused = book.pause(machine, at: start)
        #expect(MachineLease.recentInput == 30)
        #expect(paused?.isPaused == true)
    }

    @Test func theHolderIsRefusedWhilePaused() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let pausing = book.pause(machine, at: minutes(1))
        let paused = try #require(pausing)
        #expect(throws: LeaseError.paused(paused)) { try book.acquire(machine, by: first, at: minutes(2)) }
        book.renew(machine, by: first.session, at: minutes(2))
        #expect(book.lease(of: machine) == paused)
    }

    @Test func resumingContinues() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        _ = book.pause(machine, at: minutes(1))
        let resuming = book.resume(machine, at: minutes(50))
        let next = try book.acquire(machine, by: first, at: minutes(51))
        let resumed = try #require(resuming)
        #expect(!resumed.isPaused && resumed.expiresAt == minutes(80))
        #expect(next.lease.holder == first)
    }

    @Test func endingMakesTheNextLeaseAsk() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let ended = book.end(machine, because: .endedByPerson)
        let left = book.lease(of: machine)
        let next = try book.acquire(machine, by: first, at: minutes(1))
        #expect(ended?.holder == first)
        #expect(left == nil)
        #expect(next == .taken(MachineLease(machine: machine, holder: first, acquiredAt: minutes(1))))
    }

    @Test func undoMakesTheNextLeaseAsk() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        _ = book.pause(machine, at: minutes(1))
        let ended = book.end(machine, because: .undone)
        let next = try book.acquire(machine, by: second, at: minutes(2))
        #expect(ended != nil)
        #expect(next.lease.holder == second)
    }

    @Test func theSessionsEndReleasesIt() throws {
        var book = LeaseBook()
        let other = VirtualMachineID()
        _ = try book.acquire(machine, by: first, at: start)
        _ = try book.acquire(other, by: first, at: start)
        let ended = book.sessionEnded(first.session)
        #expect(Set(ended.map(\.machine)) == [machine, other])
        #expect(book.leases.isEmpty)
        #expect(throws: LeaseError.notHeld(machine)) { try book.release(machine, by: first.session) }
    }

    // A start that lost its lease reads why it ended (ADR-0074 point 15).
    @Test func remembersWhyALeaseEnded() throws {
        var book = LeaseBook()
        func taken(at date: Date) throws -> MachineLease {
            try book.acquire(machine, by: first, at: date).lease
        }

        let released = try taken(at: start)
        _ = try book.release(machine, by: first.session)
        #expect(book.lastEnd(of: machine) == EndedLease(released, .released))
        let expired = try taken(at: minutes(1))
        _ = book.expire(at: minutes(31))
        #expect(book.lastEnd(of: machine) == EndedLease(expired, .expired))
        let overtaken = try taken(at: minutes(40))
        _ = try book.acquire(machine, by: second, at: minutes(70))
        #expect(book.lastEnd(of: machine) == EndedLease(overtaken, .expired))
        _ = book.end(machine, because: .machineDeleted)
        let exited = try taken(at: minutes(80))
        _ = book.sessionEnded(first.session)
        #expect(book.lastEnd(of: machine) == EndedLease(exited, .sessionEnded))
        for reason in [LeaseEnd.endedByPerson, .undone, .machineDeleted] {
            let ended = try taken(at: minutes(90))
            _ = book.end(machine, because: reason)
            #expect(book.lastEnd(of: machine) == EndedLease(ended, reason))
        }

        _ = try taken(at: minutes(100))
        #expect(book.lastEnd(of: machine)?.reason == .machineDeleted, "a new lease leaves the last end as it was")
        #expect(book.lastEnd(of: VirtualMachineID()) == nil)
        book.forgetEnd(of: machine)
        #expect(book.lastEnd(of: machine) == nil)
        #expect(book.lease(of: machine) != nil, "forgetting the end leaves the lease")
    }

    // Nothing in the book follows a machine's state: a stopped machine keeps its lease.
    @Test func aStopKeepsIt() throws {
        var book = LeaseBook()
        _ = try book.acquire(machine, by: first, at: start)
        let expired = book.expire(at: minutes(10))
        #expect(expired.isEmpty)
        #expect(book.lease(of: machine)?.holder == first)
    }

    @Test func rejoinAdoptsOnlyAliveHolders() {
        var book = LeaseBook()
        let lease = MachineLease(machine: machine, holder: first, acquiredAt: start)
        let gone = book.adopt(lease, holderAlive: false)
        let left = book.lease(of: machine)
        let alive = book.adopt(lease, holderAlive: true)
        let other = book.adopt(MachineLease(machine: machine, holder: second, acquiredAt: start), holderAlive: true)
        #expect(!gone && left == nil)
        #expect(alive && !other)
    }

    @Test func theSameSessionReacquiringTakesNoSnapshot() {
        let mark = AgentSessionMark(
            clientKey: first.clientKey, clientName: first.name, session: first.session, startedAt: start)
        #expect(!LeaseBook.needsSnapshot(for: first, latest: mark))
        #expect(LeaseBook.needsSnapshot(for: first, latest: nil))
    }

    @Test func anotherSessionInBetweenTakesOne() {
        let mark = AgentSessionMark(
            clientKey: second.clientKey, clientName: second.name, session: second.session, startedAt: start)
        #expect(LeaseBook.needsSnapshot(for: first, latest: mark))
    }

    // End Session and Undo end the mark, so the same process's next lease has a new point to go back to.
    @Test func aSessionEndedByThePersonTakesANewSnapshot() {
        let mark = AgentSessionMark(
            clientKey: first.clientKey, clientName: first.name, session: first.session, startedAt: start,
            endedAt: start.addingTimeInterval(60))
        #expect(LeaseBook.needsSnapshot(for: first, latest: mark))
    }
}

@Suite struct SnapshotRecordTests {
    @Test func keepsTheSessionMark() throws {
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code",
            session: .process(MachineOwner(processIdentifier: 9, startedAt: Date(timeIntervalSince1970: 50))),
            startedAt: Date(timeIntervalSince1970: 1_000.7), endedAt: Date(timeIntervalSince1970: 2_000.2))
        let record = SnapshotRecord(
            name: "Before claude-code", includesMemory: false, origin: .agentSession(mark),
            hardware: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil))

        let decoded = try SnapshotRecord.decode(try record.encoded())

        #expect(decoded.session == mark)
        #expect(decoded.session?.isLive == false)
    }

    // A memory snapshot's revert has the Rosetta share its run had (ADR-0134).
    @Test func recordsRosetta() throws {
        var record = SnapshotRecord(
            name: "memory", includesMemory: true,
            hardware: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil),
            networkPath: .direct)
        #expect(try SnapshotRecord.decode(try record.encoded()).rosetta == nil, "absent is none")
        record.rosetta = true
        #expect(try SnapshotRecord.decode(try record.encoded()).rosetta == true)
    }

    @Test func aSessionsNameFitsAHundredCharacters() throws {
        let date = try #require(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(timeZone: .current, year: 2026, month: 10, day: 24, hour: 10, minute: 41)))
        #expect(SnapshotRecord.sessionName(for: "claude-code", at: date) == "Before claude-code, 2026-10-24 10:41")
        let long = SnapshotRecord.sessionName(for: String(repeating: "x", count: 300), at: date)
        #expect(long.count <= 100 && long.hasSuffix(", 2026-10-24 10:41"))
        let hardware = MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil)
        #expect(throws: Never.self) {
            try SnapshotRecord(name: long, includesMemory: false, hardware: hardware).validate()
        }
    }
}

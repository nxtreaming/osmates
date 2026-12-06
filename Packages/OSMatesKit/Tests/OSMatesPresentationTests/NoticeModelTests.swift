import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The app posts osmatesd's notices, but what the person already looks at (ADR-0110 point 9).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NoticeModelTests {
    @MainActor
    final class Center {
        var posted: [NoticeID] = []
        var skipped: [NoticeID] = []
        var withdrawn: [NoticeID] = []
        var delivered: Set<NoticeID> = []
        var releases: [ReleaseOffer?] = []
        var isDelivering = true
        // As the first post waits for the person to answer macOS' prompt for permission.
        var holdsPosts = false

        func post(_ notice: Notice) async {
            while holdsPosts, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if !Task.isCancelled {
                posted.append(notice.id)
            }
        }
    }

    @MainActor
    final class Looks {
        var appIsActive = false
        var frontmost: Int32?
    }

    let service = FakeNoticeService()
    let center = Center()
    let looks = Looks()
    static let machine = VirtualMachineID()

    func makeModel() -> NoticeModel {
        let (center, looks) = (center, looks)
        return NoticeModel(
            service: service,
            alerts: NoticeModel.Alerts(
                post: { await center.post($0) }, skip: { center.skipped.append($0.id) },
                withdraw: { center.withdrawn.append($0) }, delivered: { center.delivered },
                delivering: { center.isDelivering }, release: { center.releases.append($0) }),
            context: NoticeModel.Context(
                appIsActive: { looks.appIsActive }, frontmostProcess: { looks.frontmost }),
            timing: NoticeModel.Timing(poll: .milliseconds(50), retry: .milliseconds(20)))
    }

    static func notice(
        _ sequence: UInt64, _ subject: NoticeSubject, id: NoticeID? = nil, handled: Bool = false,
        withdrawn: Bool = false
    ) -> Notice {
        Notice(
            id: id ?? .ready(machine), sequence: sequence, subject: subject, isHandled: handled,
            isWithdrawn: withdrawn)
    }

    static let ready = notice(1, .ready(machine: machine, name: "win11", kind: .installed(.windows)))
    static let stopped = notice(
        2, .creationStopped(machine: machine, name: "win11", explanation: Explanation(problem: "Stopped.")),
        id: .creation(machine))
    static let hang = notice(
        3, .notResponding(machine: machine, name: "dev", hasDisplay: true, worker: 77), id: .hang(machine))
    static let room = notice(4, .roomRunningLow(volume: "Macintosh HD", free: 12 << 30), id: .room)
    static let diffID = NoticeID.diff(9, startedAt: Date(timeIntervalSince1970: 1000))
    static let diff = notice(
        5, .diffTaken(machine: machine, name: "sbx", path: "/d", changes: 1, returnPaths: 0), id: diffID)

    // Each posted, then marked handled in osmatesd.
    @Test func postsWhatNobodyLooksAt() async throws {
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.ready, Self.stopped, Self.hang, Self.room, Self.diff])
        try await eventually(timeout: .seconds(5)) { center.posted.count == 5 }

        #expect(
            center.posted == [.ready(Self.machine), .creation(Self.machine), .hang(Self.machine), .room, Self.diffID])
        try await eventually(timeout: .seconds(5)) { await service.handled.count == 5 }
        #expect(center.skipped.isEmpty)
    }

    @Test func skipsReadyAndStoppedWhileTheAppIsActive() async throws {
        looks.appIsActive = true
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.ready, Self.stopped])
        try await eventually(timeout: .seconds(5)) { center.skipped.count == 2 }

        #expect(center.posted.isEmpty)
        try await eventually(timeout: .seconds(5)) {
            await service.handled == [.ready(Self.machine), .creation(Self.machine)]
        }
    }

    @Test func skipsAHangWhileItsWorkerIsInFront() async throws {
        looks.frontmost = 77
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.hang])
        try await eventually(timeout: .seconds(5)) { center.skipped == [.hang(Self.machine)] }
        looks.frontmost = 78
        let other = Self.notice(
            6, .notResponding(machine: VirtualMachineID(), name: "web", hasDisplay: true, worker: 79),
            id: .hang(VirtualMachineID()))
        await service.add([other])
        try await eventually(timeout: .seconds(5)) { center.posted == [other.id] }
    }

    // No window says them: a banner even with OSMates in front, and for a machine left out at login (ADR-0123
    // point 10) or left stopped by its watchdog (ADR-0158).
    @Test func postsRoomAndDiffsAlways() async throws {
        looks.appIsActive = true
        looks.frontmost = 77
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }
        let login = Self.notice(
            6, .notStartedAtLogin(machine: Self.machine, name: "dev", explanation: Explanation(problem: "No room.")),
            id: .login(Self.machine))
        let watchdog = Self.notice(
            7,
            .stoppedByWatchdog(machine: Self.machine, name: "dev", explanation: Watchdog.leftStopped(name: "dev")),
            id: .watchdog(Self.machine))

        await service.add([Self.room, Self.diff, login, watchdog])
        try await eventually(timeout: .seconds(5)) {
            center.posted == [.room, Self.diffID, .login(Self.machine), .watchdog(Self.machine)]
        }
    }

    // The machine's window shows no figure, so the warning posts even with it in front (ADR-0149).
    @Test func postsAMemoryNoticeWithTheMachinesWindowInFront() async throws {
        looks.appIsActive = true
        looks.frontmost = 77
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }
        let budget = MemoryBudget(
            for: VirtualMachineSpec(
                name: "dev", cpuCount: 1, memorySize: 4 << 30,
                boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))))
        let memory = Self.notice(
            6,
            .overMemoryBudget(
                machine: Self.machine, name: "dev",
                memory: MachineMemory(footprint: 600 << 20, peak: 600 << 20, budget: budget, isOverBudget: true)),
            id: .memory(Self.machine))

        await service.add([memory])
        try await eventually(timeout: .seconds(5)) { center.posted == [.memory(Self.machine)] }
        #expect(center.skipped.isEmpty)
    }

    @Test func aSkippedNoticeIsNeverPostedLater() async throws {
        looks.appIsActive = true
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.ready])
        try await eventually(timeout: .seconds(5)) { center.skipped == [.ready(Self.machine)] }
        looks.appIsActive = false
        // The same page again before osmatesd marked it, then as osmatesd has it.
        await service.add([Self.ready])
        var handled = Self.ready
        handled.isHandled = true
        await service.add([handled])
        try await eventually(timeout: .seconds(5)) { await service.polls.count >= 4 }

        #expect(center.posted.isEmpty)
    }

    @Test func withdrawsWhatOsmatesdWithdrew() async throws {
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.hang])
        try await eventually(timeout: .seconds(5)) { center.posted == [.hang(Self.machine)] }
        var withdrawn = Self.hang
        withdrawn.sequence = 7
        withdrawn.isWithdrawn = true
        await service.add([withdrawn])

        try await eventually(timeout: .seconds(5)) { center.withdrawn == [.hang(Self.machine)] }
        #expect(center.posted == [.hang(Self.machine)])
    }

    // ADR-0240: the update item follows osmatesd's notice, the one it held from an earlier start too.
    @Test func followsTheReleaseOfTheUpdateNotice() async throws {
        let offer = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")
        let held = Self.notice(1, .updateAvailable(offer), id: .update, handled: true)
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([held])
        try await eventually(timeout: .seconds(5)) { center.releases.last == offer }
        await service.add([Self.notice(2, .updateAvailable(offer), id: .update, withdrawn: true)])
        try await eventually(timeout: .seconds(5)) { center.releases.last == .some(nil) }
        await service.add([Self.notice(3, .updateAvailable(offer), id: .update)])
        try await eventually(timeout: .seconds(5)) { center.releases.last == offer }

        let restarted = Date(timeIntervalSince1970: 2000)
        await service.add([NoticePage(startedAt: restarted, notices: [])])
        try await eventually("a new osmatesd without it", timeout: .seconds(5)) { center.releases.last == .some(nil) }
        #expect(center.posted == [.update] && center.skipped.isEmpty)
    }

    // Notices are not kept across a restart of osmatesd: what it no longer has goes, but diffs.
    @Test func removesDeliveredNoticesAfterOsmatesdRestarted() async throws {
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }
        await service.add([Self.ready])
        try await eventually(timeout: .seconds(5)) { center.posted == [.ready(Self.machine)] }

        let kept = Self.notice(1, .roomRunningLow(volume: "Macintosh HD", free: 1), id: .room)
        center.delivered = [.ready(Self.machine), .hang(Self.machine), .room, Self.diffID]
        // The old sequence finds nothing in the new osmatesd; the app asks again from its start.
        let restarted = Date(timeIntervalSince1970: 2000)
        await service.add([
            NoticePage(startedAt: restarted, notices: []), NoticePage(startedAt: restarted, notices: [kept]),
        ])

        try await eventually(timeout: .seconds(5)) {
            Set(center.withdrawn) == [.ready(Self.machine), .hang(Self.machine)]
        }
        try await eventually(timeout: .seconds(5)) { center.posted == [.ready(Self.machine), .room] }
        let polls = await service.polls
        #expect(polls.dropFirst().contains { $0.after == nil })
    }

    // What an earlier app delivered and osmatesd no longer holds, as after a restart of the Mac, goes at the first page.
    @Test func removesWhatItDeliveredBeforeItStarted() async throws {
        center.delivered = [.hang(Self.machine), .room, .ready(Self.machine), Self.diffID]
        var room = Self.room
        room.isHandled = true
        await service.add([room])
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        try await eventually(timeout: .seconds(5)) {
            Set(center.withdrawn) == [.hang(Self.machine), .ready(Self.machine)]
        }
        try await eventually(timeout: .seconds(5)) { await service.polls.count >= 2 }
        #expect(center.posted.isEmpty)
        #expect(Set(center.withdrawn) == [.hang(Self.machine), .ready(Self.machine)], "the room stands, diffs stay")
    }

    // The first post waits for the person's answer to macOS' prompt; polls go on, and a withdrawal meanwhile wins.
    @Test func aPostThatWaitsHoldsNeitherPollsNorWithdrawals() async throws {
        center.holdsPosts = true
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        await service.add([Self.hang, Self.room])
        try await eventually(timeout: .seconds(5)) { await service.handled == [.hang(Self.machine), .room] }
        var withdrawn = Self.hang
        withdrawn.sequence = 7
        withdrawn.isWithdrawn = true
        await service.add([withdrawn])
        try await eventually(timeout: .seconds(5)) { center.withdrawn == [.hang(Self.machine)] }
        let polls = await service.polls.count
        try await eventually(timeout: .seconds(5)) { await service.polls.count > polls + 1 }
        #expect(center.posted.isEmpty)

        center.holdsPosts = false
        try await eventually(timeout: .seconds(5)) { center.posted == [.room] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(center.posted == [.room])
    }

    @Test func neverPostsAHandledNotice() async throws {
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        var handled = Self.room
        handled.isHandled = true
        await service.add([handled])
        try await eventually(timeout: .seconds(5)) { await service.polls.count >= 2 }

        #expect(center.posted.isEmpty && center.skipped.isEmpty)
        #expect(await service.handled.isEmpty)
    }

    @Test func reportsWhetherMacOSLetsItNotify() async throws {
        center.isDelivering = false
        let model = makeModel()
        let running = Task { await model.run() }
        defer { running.cancel() }

        try await eventually(timeout: .seconds(5)) { await service.polls.count >= 2 }
        #expect(await service.polls.allSatisfy { !$0.delivering })
        center.isDelivering = true
        let count = await service.polls.count
        try await eventually(timeout: .seconds(5)) { await service.polls.count > count + 1 }
        #expect(await service.polls.last?.delivering == true)
    }
}

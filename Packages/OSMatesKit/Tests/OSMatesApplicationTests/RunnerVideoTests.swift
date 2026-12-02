import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A recording's video in the worker takes frames only while its session holds the lease and the person has not paused
// it, and ends with osmatesd's word, the machine's stop, osmatesd's loss or a volume without room (ADR-0101 point 13).
extension VirtualMachineRunnerTests {
    static let videoFile = URL(filePath: "/Recordings/machine/rec-0123456789ab/video-1.mp4")
    static let videoLimits = VideoLimits(maxBytes: 1 << 30)

    func shownMachine(
        videoRoomCheck: Duration = .seconds(10), videoEndLimit: Duration = .seconds(2),
        capacity: (@Sendable (URL) throws -> LibraryVolume)? = nil
    )
        async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        return try await runningMachine(
            spec, capacity: capacity, videoRoomCheck: videoRoomCheck, videoEndLimit: videoEndLimit)
    }

    var session: AgentSessionID { Self.lease.holder.session }

    @Test(.timeLimit(.minutes(1))) func appendsOnlyWhileTheSessionsLeaseIsActive() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        _ = try await runner.beginControl(ControlState(Self.lease))
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        #expect(video.file == Self.videoFile && video.limits == Self.videoLimits)
        #expect(video.holds == [false])
        var paused = Self.lease
        paused.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        try await runner.showControl(ControlState(paused))
        #expect(video.isHeld, "the person has the machine")
        try await runner.showControl(ControlState(Self.lease))
        #expect(!video.isHeld, "the person gave it back")
        try await runner.showControl(nil)
        #expect(video.isHeld, "the lease ended")
        machine.finish(with: .stopped)
        await run.value
    }

    // The person's own take-over pauses the lease in the worker before osmatesd hears of it.
    @Test(.timeLimit(.minutes(1))) func holdsFromThePersonsTouch() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        _ = try await runner.beginControl(ControlState(Self.lease))
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        #expect(!video.isHeld)
        await runner.personTookControl()
        #expect(video.isHeld, "Take Control")
        try await runner.showControl(ControlState(Self.lease))
        #expect(!video.isHeld, "osmatesd's resume")
        await runner.personUsedWindow()
        #expect(video.isHeld, "a click into the window")
        try await runner.showControl(nil)
        _ = try await runner.beginControl(ControlState(Self.lease))
        #expect(video.isHeld, "a lease that starts right after the person's input starts paused")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func holdsBetweenLeases() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        #expect(video.holds == [true], "no lease")
        var other = Self.lease
        other.holder.session = .process(
            MachineOwner(processIdentifier: 600, startedAt: Date(timeIntervalSince1970: 100)))
        _ = try await runner.beginControl(ControlState(other))
        #expect(video.isHeld, "another session's lease")
        var paused = Self.lease
        paused.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        try await runner.showControl(ControlState(paused))
        #expect(video.isHeld, "its own session's lease, paused")
        #expect(!video.holds.contains(false))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func finishesAtTheMachinesStopBeforeOsmatesdHearsOfIt() async throws {
        let (runner, machine, run, coordinator) = try await shownMachine()
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        machine.finish(with: .stopped)
        try await eventually { coordinator.reportedStates.last == .stopped }
        #expect(video.ends == [.machineStopped], "ended before the stop's report")
        await run.value
        let summary = try await runner.stopVideo(session: session)
        #expect(summary?.end == .machineStopped)
        #expect(try await runner.stopVideo(session: session) == nil, "osmatesd takes it once")
    }

    @Test(.timeLimit(.minutes(1))) func finishesWhenOsmatesdsSessionEnds() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        await runner.rejoin()
        #expect(video.ends == [.osmatesdLost])
        #expect(try await runner.stopVideo(session: session)?.end == .osmatesdLost)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func stopsTheVideoOsmatesdAsksFor() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        let other = AgentSessionID.process(
            MachineOwner(processIdentifier: 600, startedAt: Date(timeIntervalSince1970: 100)))
        #expect(try await runner.stopVideo(session: other) == nil)
        #expect(try await runner.stopVideo(session: session)?.end == .closed)
        #expect(video.ends == [.closed])
        machine.finish(with: .stopped)
        await run.value
        #expect(video.ends == [.closed], "a stopped video ends once")
    }

    @Test(.timeLimit(.minutes(1))) func stopsAtItsBudget() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        let limits = VideoLimits(maxBytes: 4 << 20)
        try await runner.startVideo(into: Self.videoFile, session: session, limits: limits)
        let video = try #require(machine.videos.first)
        #expect(video.limits.maxBytes == 4 << 20, "what is left of the recording's budget")
        video.endByItself(.capped)
        #expect(try await runner.stopVideo(session: session)?.end == .capped)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func endsOnAVolumeWithoutRoom() async throws {
        let free = Mutex<UInt64>(HostRoom.toRun + 1)
        let (runner, machine, run, _) = try await shownMachine(
            videoRoomCheck: .milliseconds(20),
            capacity: { _ in
                let bytes = free.withLock { $0 }
                return LibraryVolume(name: "Data", available: bytes, free: bytes)
            })
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        try await Task.sleep(for: .milliseconds(100))
        #expect(video.ends.isEmpty, "room enough")
        free.withLock { $0 = HostRoom.toRun - 1 }
        try await eventually { video.ends == [.lowRoom] }
        #expect(try await runner.stopVideo(session: session)?.end == .lowRoom)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func keepsOneVideoASession() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let next = URL(filePath: "/Recordings/machine/rec-ba9876543210/video-1.mp4")
        try await runner.startVideo(into: next, session: session, limits: Self.videoLimits)
        #expect(machine.videos.map(\.file) == [Self.videoFile, next])
        #expect(machine.videos.first?.ends == [.osmatesdLost], "one an osmatesd before left")
        #expect(try await runner.stopVideo(session: session)?.end == .closed)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func passesOnTheWritersRefusal() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        machine.refuseVideos(FakeMachineError.noDisplay)
        await #expect(throws: ServiceError.videoRefused(String(describing: FakeMachineError.noDisplay))) {
            try await runner.startVideo(into: Self.videoFile, session: self.session, limits: Self.videoLimits)
        }
        #expect(machine.videos.isEmpty)
        #expect(try await runner.stopVideo(session: session) == nil, "no video kept")
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd's stop after its start's deadline finds the video the start went on to make.
    @Test(.timeLimit(.minutes(1))) func aStopWaitsForTheStartUnderWay() async throws {
        let (runner, machine, run, _) = try await shownMachine()
        machine.holdVideoStarts(true)
        let start = Task {
            try await runner.startVideo(into: Self.videoFile, session: self.session, limits: Self.videoLimits)
        }
        try await eventually { machine.heldVideoStarts == 1 }
        let stop = Task { try await runner.stopVideo(session: self.session) }
        try await Task.sleep(for: .milliseconds(50))
        machine.holdVideoStarts(false)
        try await start.value
        #expect(try await stop.value?.end == .closed)
        #expect(machine.videos.first?.ends == [.closed])
        machine.finish(with: .stopped)
        await run.value
    }

    // The stop's report ended the machine's videos before this one's writer started.
    @Test(.timeLimit(.minutes(1))) func endsAVideoThatStartedAsTheMachineStopped() async throws {
        let (runner, machine, run, coordinator) = try await shownMachine()
        machine.holdVideoStarts(true)
        let start = Task {
            try await runner.startVideo(into: Self.videoFile, session: self.session, limits: Self.videoLimits)
        }
        try await eventually { machine.heldVideoStarts == 1 }
        machine.finish(with: .stopped)
        try await eventually { coordinator.reportedStates.last == .stopped }
        machine.holdVideoStarts(false)
        try await start.value
        await run.value
        #expect(try await runner.stopVideo(session: session)?.end == .machineStopped)
        #expect(machine.videos.first?.ends == [.machineStopped])
    }

    @Test(.timeLimit(.minutes(1))) func reportsTheStopWithoutWaitingForAWriterThatNeverEnds() async throws {
        let (runner, machine, run, coordinator) = try await shownMachine(videoEndLimit: .milliseconds(100))
        try await runner.startVideo(into: Self.videoFile, session: session, limits: Self.videoLimits)
        let video = try #require(machine.videos.first)
        video.stallFinish(true)
        machine.finish(with: .stopped)
        try await eventually { coordinator.reportedStates.last == .stopped }
        #expect(video.ends.isEmpty, "the writer still finishes")
        video.stallFinish(false)
        await run.value
        #expect(try await runner.stopVideo(session: session)?.end == .machineStopped)
    }

    @Test(.timeLimit(.minutes(1))) func refusesAVideoOfAMachineWithoutADisplay() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        await #expect(throws: ServiceError.videoRefused(String(describing: FakeMachineError.noDisplay))) {
            try await runner.startVideo(into: Self.videoFile, session: self.session, limits: Self.videoLimits)
        }
        machine.finish(with: .stopped)
        await run.value
        await #expect(throws: ServiceError.workerNotReady(spec.id)) {
            try await runner.startVideo(into: Self.videoFile, session: self.session, limits: Self.videoLimits)
        }
    }
}

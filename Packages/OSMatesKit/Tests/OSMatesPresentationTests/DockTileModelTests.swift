import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Observation
import Synchronization
import Testing

// ADR-0009.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct DockTileModelTests {
    let clock = ManualClock()
    let display = FakeDisplayPictures()

    final class Changes: Sendable {
        let count = Mutex(0)
    }

    static let first = FrameID(epoch: DisplayEpoch(rawValue: 7), number: 1)
    static let second = FrameID(epoch: DisplayEpoch(rawValue: 7), number: 2)

    func model() -> DockTileModel {
        let display = display
        return DockTileModel(
            source: DockTileModel.Source(
                countedFrame: { await display.countedFrame() },
                picture: { try await display.picture(maxPixelSize: $0) }),
            timing: DockTileModel.Timing(interval: .seconds(1), clock: clock))
    }

    nonisolated static func report(
        _ state: VirtualMachineState, display: DisplaySpec? = DisplaySpec(width: 1280, height: 800),
        isTakingSnapshot: Bool = false, isSuspending: Bool = false
    ) -> MachineReport {
        MachineReport(
            state: state, display: display, isTakingSnapshot: isTakingSnapshot, isSuspending: isSuspending)
    }

    // The next look, once the last one waits out its second.
    func nextSecond() async throws {
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(1))
    }

    @Test func showsTheScreenOnceTheMachineRuns() async throws {
        let tile = model()
        tile.show(Self.report(.starting))
        #expect(tile.screen == nil)

        tile.show(Self.report(.running))

        try await eventually(timeout: .seconds(3)) { tile.screen != nil }
        #expect(display.pictureSizes == [DockTileModel.pixelSize])
        #expect(DockTileModel.pixelSize == 256)
        tile.show(nil)
    }

    @Test func takesTheScreenAgainOnlyOnceTheCountedFrameMoved() async throws {
        display.show(frame: Self.first)
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }

        try await nextSecond()
        try await nextSecond()
        #expect(display.pictureSizes.count == 1)

        display.show(frame: Self.second, png: Data([2]))
        try await nextSecond()

        try await eventually(timeout: .seconds(3)) { tile.screen?.png == Data([2]) }
        #expect(display.pictureSizes.count == 2)
        tile.show(nil)
    }

    // As on Virtualization.framework, where no frame is counted without a capture.
    @Test func keepsATakenScreenOnlyWhenItsPixelsChanged() async throws {
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        #expect(display.pictureSizes.count == 1, "one look a second")
        let changes = Changes()
        withObservationTracking {
            _ = tile.screen
        } onChange: {
            changes.count.withLock { $0 += 1 }
        }

        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(3)) { display.pictureSizes.count == 2 }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        #expect(changes.count.withLock { $0 } == 0)

        display.show(png: Data([2]))
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(3)) { tile.screen?.png == Data([2]) }
        #expect(changes.count.withLock { $0 } == 1)
        tile.show(nil)
    }

    nonisolated static let held = [
        report(.paused), report(.stopping), report(.running, isTakingSnapshot: true),
        report(.running, isSuspending: true),
    ]

    @Test(arguments: held)
    func aHeldGuestKeepsTheLastScreenAndIsNotLookedAt(_ held: MachineReport) async throws {
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }

        tile.show(held)
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 0 }
        clock.advance(by: .seconds(5))
        display.show(png: Data([2]))
        try await Task.sleep(for: .milliseconds(50))

        #expect(display.pictureSizes.count == 1)
        #expect(tile.screen?.png == Data([1]))

        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen?.png == Data([2]) }
        tile.show(nil)
    }

    // The report comes while the look reads the frame, before it asks for the picture.
    @Test(arguments: held)
    func aGuestHeldDuringTheFrameReadIsNotLookedAt(_ held: MachineReport) async throws {
        display.holdFrames()
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { display.frameReads == 1 }

        tile.show(held)
        display.releaseFrames()
        try await Task.sleep(for: .milliseconds(50))

        #expect(display.pictureSizes.isEmpty)
        #expect(tile.screen == nil)
        #expect(clock.sleepers == 0)
    }

    @Test(arguments: [VirtualMachineState.stopped, .failed, .suspended])
    func anEndedMachineShowsTheAppIcon(_ state: VirtualMachineState) async throws {
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }

        tile.show(Self.report(state))

        #expect(tile.screen == nil)
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 0 }
    }

    @Test func theEndOfTheReportsShowsTheAppIcon() async throws {
        let tile = model()
        let (reports, continuation) = AsyncStream<MachineReport>.makeStream()
        let following = Task { await tile.follow(reports) }
        continuation.yield(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }

        continuation.finish()
        await following.value

        #expect(tile.screen == nil)
    }

    @Test func aMachineWithoutADisplayTakesNoPicture() async throws {
        let tile = model()

        tile.show(Self.report(.running, display: nil))
        try await Task.sleep(for: .milliseconds(50))

        #expect(display.pictureSizes.isEmpty && clock.sleepers == 0)
        #expect(tile.screen == nil)
    }

    @Test func aFailedPictureKeepsTheLastScreen() async throws {
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }
        display.failPictures(true)
        display.show(png: Data([2]))

        try await nextSecond()
        try await eventually(timeout: .seconds(3)) { display.pictureSizes.count == 2 }
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        #expect(tile.screen?.png == Data([1]))

        display.failPictures(false)
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(3)) { tile.screen?.png == Data([2]) }
        tile.show(nil)
    }

    @Test func aPictureThatComesAfterThePauseIsDropped() async throws {
        display.holdPictures()
        let tile = model()
        tile.show(Self.report(.running))
        try await eventually(timeout: .seconds(3)) { display.pictureSizes.count == 1 }

        tile.show(Self.report(.paused))
        display.releasePictures()
        try await Task.sleep(for: .milliseconds(50))

        #expect(tile.screen == nil)
        #expect(clock.sleepers == 0)
    }

    // The fake engine counts its frames, as the engine does.
    @Test func looksAtTheRunnersMachine() async throws {
        let spec = VirtualMachineSpec(
            name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/dev/nvram.bin"))),
            display: DisplaySpec(width: 1280, height: 800), guestSystem: .linux)
        let engine = FakeEngine()
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 7, coordinator: FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec)),
            engine: engine, hostNetwork: FakeHostNetwork(), guestAgents: .success(FakeGuestAgent.packages))
        let tile = DockTileModel(
            source: DockTileModel.Source(runner: runner),
            timing: DockTileModel.Timing(interval: .seconds(1), clock: clock))
        let following = Task { await tile.follow(await runner.reports()) }
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually(timeout: .seconds(3)) { tile.screen != nil }
        let machine = try #require(engine.machines.first)

        try await nextSecond()
        try await eventually(timeout: .seconds(3)) { clock.sleepers == 1 }
        #expect(machine.screenshotSizes == [DockTileModel.pixelSize])

        machine.finish(with: .stopped)
        await run.value
        await following.value
        #expect(tile.screen == nil)
    }
}

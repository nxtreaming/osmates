import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0193 point 7: a Linux guest's 3D driver that took no blob alignment gets 4 KiB pages from its machine's next
// start, one that took it gives them back, and the run's window says Vulkan waits for the restart.
extension VirtualMachineRunnerTests {
    static let libraryLock = URL(filePath: "/fake/Machines/dev.osmatesvm/worker.lock")

    func pagesRun(
        _ spec: VirtualMachineSpec, lock: URL? = libraryLock, installation: MachineAssignment.Installation? = nil
    ) async throws -> (FakeMachine, Task<Void, Never>, FakeWorkerCoordinator, LatestReport) {
        let assignment = MachineAssignment(spec: spec, lock: lock, installation: installation)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = makeRunner(coordinator)
        let reports = LatestReport(await runner.reports())
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        return (try #require(engine.machines.first), run, coordinator, reports)
    }

    func pages(_ coordinator: FakeWorkerCoordinator) -> [Bool] {
        coordinator.events.compactMap { if case .gpuPages(let fourKiB) = $0 { fourKiB } else { nil } }
    }

    func linux(fourKiBPages: Bool? = nil, system: GuestOperatingSystem = .linux) -> VirtualMachineSpec {
        var spec = spec
        spec.guestSystem = system
        spec.fourKiBPages = fourKiBPages
        return spec
    }

    // The first start on 16 KiB pages: osmatesd hears once, however often the driver starts again in the run.
    @Test func asksFor4KiBPagesWhenTheDriverTookNoBlobAlignment() async throws {
        let (machine, run, coordinator, reports) = try await pagesRun(linux())

        machine.emit(.gpuDriverReady(blobAlignment: false))
        try await eventually { pages(coordinator) == [true] }
        try await eventually { reports.report?.vulkanOffUntilRestart == true }
        machine.emit(.restarted(lastScreen: nil))
        machine.emit(.gpuDriverReady(blobAlignment: false))
        try await Task.sleep(for: .milliseconds(100))

        #expect(pages(coordinator) == [true])
        machine.finish(with: .stopped)
        await run.value
    }

    // The next start has them, and a driver that still needs them changes nothing.
    @Test func keepsThePagesTheRunHasWhenTheDriverNeedsThem() async throws {
        let (machine, run, coordinator, reports) = try await pagesRun(linux(fourKiBPages: true))

        machine.emit(.gpuDriverReady(blobAlignment: false))
        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }

        #expect(pages(coordinator).isEmpty && reports.report?.vulkanOffUntilRestart == false)
        machine.finish(with: .stopped)
        await run.value
    }

    // A kernel that took blob alignment, after an upgrade, gives the Mac's pages back from the next start; Venus runs on
    // 4 KiB pages meanwhile, so the window says nothing.
    @Test func givesTheMacsPagesBackOnceTheDriverTakesBlobAlignment() async throws {
        let (machine, run, coordinator, reports) = try await pagesRun(linux(fourKiBPages: true))

        machine.emit(.gpuDriverReady(blobAlignment: true))
        try await eventually { pages(coordinator) == [false] }

        #expect(reports.report?.vulkanOffUntilRestart == false)
        machine.finish(with: .stopped)
        await run.value
    }

    // Another driver in the same run, as after kexec into a newer kernel, takes back what the first asked for.
    @Test func takesTheLatestDriversAnswerInARun() async throws {
        let (machine, run, coordinator, reports) = try await pagesRun(linux())

        machine.emit(.gpuDriverReady(blobAlignment: false))
        try await eventually { reports.report?.vulkanOffUntilRestart == true }
        machine.emit(.gpuDriverReady(blobAlignment: true))
        try await eventually { pages(coordinator) == [true, false] }
        try await eventually { reports.report?.vulkanOffUntilRestart == false }

        machine.finish(with: .stopped)
        await run.value
    }

    // A Windows guest's VM has 4 KiB pages whatever its driver took, and a Linux guest whose driver took blob
    // alignment keeps the Mac's.
    @Test func leavesWindowsAndALinuxGuestWithBlobAlignmentAlone() async throws {
        let (windows, windowsRun, windowsCoordinator, _) = try await pagesRun(linux(system: .windows))
        windows.emit(.gpuDriverReady(blobAlignment: false))
        windows.emit(.guestKernelFault(Self.panic))
        try await eventually { windowsCoordinator.events.contains(.guestKernelFault(Self.panic)) }
        #expect(pages(windowsCoordinator).isEmpty)
        windows.finish(with: .stopped)
        await windowsRun.value
    }

    @Test func leavesALinuxGuestWithBlobAlignmentOnTheMacsPages() async throws {
        let (machine, run, coordinator, _) = try await pagesRun(linux())
        machine.emit(.gpuDriverReady(blobAlignment: true))
        machine.emit(.guestKernelFault(Self.panic))
        try await eventually { coordinator.events.contains(.guestKernelFault(Self.panic)) }
        #expect(pages(coordinator).isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A creation's set-up boot tells osmatesd, which records it in the staged machine, but its window waits for no
    // restart; neither does a spec file's machine, which starts again from its file.
    @Test(arguments: [true, false]) func tellsWithoutTheRestartNoteOutsideTheLibrary(_ creation: Bool) async throws {
        let (machine, run, coordinator, reports) = try await pagesRun(
            linux(), lock: creation ? Self.installationLock : nil,
            installation: creation ? Self.installation : nil)

        machine.emit(.gpuDriverReady(blobAlignment: false))
        try await eventually { pages(coordinator) == [true] }

        #expect(reports.report?.vulkanOffUntilRestart == false)
        machine.finish(with: .stopped)
        await run.value
    }
}

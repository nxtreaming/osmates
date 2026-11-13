import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A machine's shares and the files dropped on its window and dragged off it, through the runner (ADR-0043).
extension VirtualMachineRunnerTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))
    static let docs = SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs"), readOnly: true)
    static let protected = [URL(filePath: "/fake/Machines"), URL(filePath: "/fake/Images")]

    func shareMachine(
        shares: [SharedFolder] = [], files: FakeHostFileSystem = FakeHostFileSystem(),
        system: GuestOperatingSystem = .windows, policy: OrganizationPolicy = .unmanaged
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        if system == .windows {
            spec.boot = .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                    processor: .standard))
        }
        spec.guestSystem = system
        spec.display = DisplaySpec(width: 800, height: 600)
        spec.shares = shares
        let assignment = MachineAssignment(spec: spec, protectedFolders: Self.protected)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20)),
            guestAgents: .success(FakeGuestAgent.packages),
            clipboardHost: ClipboardHost(
                pasteboard: FakeHostPasteboard(), files: files, folder: "/tmp/OSMates Clipboard/\(spec.id)"),
            policy: policy)
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: system)
            guest.sharesRoot = system == .windows ? "Z:\\" : SharePaths.macOSRoot
            if system == .macOS {
                guest.clipboardStagingFolder = Self.macOSStaging
            }
        }
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func opensTheSharesBeforeTheMachineStarts() async throws {
        engine.unopenableFolders = [Self.docs.folder]
        let (runner, machine, run, coordinator) = try await shareMachine(shares: [Self.work, Self.docs])

        #expect(machine.shareChanges == [[Self.work, Self.docs]])
        #expect(machine.protectedFolders == Self.protected, "the folders osmatesd keeps out")
        let shares = await runner.shares()
        #expect(shares.map(\.share) == [Self.work, Self.docs])
        #expect(shares[0].problem == nil && shares[1].problem != nil)
        // The machine starts without the share it cannot open, and says so.
        #expect(coordinator.events.contains(.shareUnavailable(name: "docs", reason: "the worker cannot open it")))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func changesSharesWhileItRuns() async throws {
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work])

        try await runner.apply(.share(Self.docs))
        #expect(machine.shareChanges.last == [Self.work, Self.docs])
        #expect(await runner.shares().map(\.share) == [Self.work, Self.docs])

        // A folder the worker cannot open fails the change, and the guest keeps what it saw.
        machine.unopenableFolders = [URL(filePath: "/Users/dat/secret")]
        let secret = SharedFolder(name: "secret", folder: URL(filePath: "/Users/dat/secret"))
        await #expect(throws: ServiceError.shareUnavailable("the worker cannot open it")) {
            try await runner.apply(.share(secret))
        }
        #expect(machine.shareChanges.last == [Self.work, Self.docs])
        #expect(await runner.shares().map(\.share) == [Self.work, Self.docs])

        try await runner.apply(.unshare(name: "work"))
        #expect(machine.shareChanges.last == [Self.docs])
        #expect(machine.protectedFolders == Self.protected)
        #expect(await runner.assignment?.spec.shares == [Self.docs])
        machine.finish(with: .stopped)
        await run.value
    }

    // Read Only alone: the guest gets the share again with the flag, its folder as the run has it.
    @Test(.timeLimit(.minutes(1))) func flipsReadOnlyWhileItRuns() async throws {
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work, Self.docs])

        try await runner.apply(.shareReadOnly(name: "Work", readOnly: true))

        var work = Self.work
        work.readOnly = true
        #expect(machine.shareChanges.last == [work, Self.docs])
        #expect(await runner.assignment?.spec.shares == [work, Self.docs])
        machine.finish(with: .stopped)
        await run.value
    }

    // Each change starts from the list the one before left, so two at once lose neither.
    @Test(.timeLimit(.minutes(1))) func appliesChangesOneAtATime() async throws {
        let (runner, machine, run, _) = try await shareMachine()
        let shares = (0..<8).map { SharedFolder(name: "s\($0)", folder: URL(filePath: "/Users/dat/s\($0)")) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for share in shares {
                group.addTask { try await runner.apply(.share(share)) }
            }
            try await group.waitForAll()
        }

        #expect(Set(machine.shareChanges.last ?? []) == Set(shares))
        #expect(machine.shareChanges.map(\.count) == Array(1...8), "each from the list before it")
        #expect(Set(await runner.assignment?.spec.shares ?? []) == Set(shares))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func dropsFilesInASharePathAndCopiesTheRest() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/work/a/b.txt"] = Data("txt".utf8)
        files[file: "/Users/dat/elsewhere/b.png"] = Data("png".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }

        let effect = try await runner.drop(
            ["/Users/dat/work/a/b.txt", "/Users/dat/elsewhere/b.png"], at: DisplayPoint(x: 400, y: 300)
        ) { _ in }

        #expect(effect == .copy)
        let drop = try #require(machine.guest.drops.first)
        #expect(drop.point == DisplayPoint(x: 400, y: 300))
        #expect(drop.paths.first == "Z:\\work\\a\\b.txt", "a share's file goes as its path on the share's drive")
        #expect(drop.paths.count == 2 && drop.paths[1].hasSuffix("\\b.png"), "the other is copied in first")
        #expect(machine.guest.clipboardSets.isEmpty, "the guest's clipboard stays as it was")
        #expect(
            machine.performed == [.move(to: DisplayPoint(x: 400, y: 300))],
            "the tablet goes where the agent left Windows' pointer")
        #expect(try await runner.displayState().pointer == DisplayPoint(x: 400, y: 300))
        machine.finish(with: .stopped)
        await run.value
    }

    // A folder's file URL ends with a slash.
    @Test(.timeLimit(.minutes(1))) func dropsAFolderInAShareByItsPath() async throws {
        let files = FakeHostFileSystem()
        files.addFolder("/Users/dat/work/folder")
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        let commands = machine.guest.commands.count

        _ = try await runner.drop(["/Users/dat/work/folder/"], at: DisplayPoint(x: 1, y: 1)) { _ in }

        #expect(machine.guest.drops.first?.paths == ["Z:\\work\\folder"])
        #expect(machine.guest.commands.count == commands, "nothing is copied")
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest does not see a share the worker could not open: its files are copied in.
    @Test(.timeLimit(.minutes(1))) func copiesWhatAShareLeftOutHolds() async throws {
        engine.unopenableFolders = [Self.docs.folder]
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/docs/c.txt"] = Data("c".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work, Self.docs], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        let commands = machine.guest.commands.count

        _ = try await runner.drop(["/Users/dat/docs/c.txt"], at: DisplayPoint(x: 1, y: 1)) { _ in }

        let paths = try #require(machine.guest.drops.first?.paths)
        #expect(paths.count == 1 && paths[0] != "Z:\\docs\\c.txt" && paths[0].hasSuffix("\\c.txt"))
        #expect(machine.guest.commands.count > commands, "copied in first")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func refusesADropOffTheDisplay() async throws {
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work])
        await #expect(throws: ServiceError.self) {
            _ = try await runner.drop(["/Users/dat/work/a"], at: DisplayPoint(x: 800, y: 10)) { _ in }
        }
        #expect(machine.guest.drops.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func takesNoDropOnOtherGuests() async throws {
        var linux = spec
        linux.display = DisplaySpec(width: 800, height: 600)
        linux.guestSystem = .linux
        let (runner, machine, run, _) = try await runningMachine(linux)
        await #expect(throws: ServiceError.self) {
            _ = try await runner.drop(["/Users/dat/a"], at: DisplayPoint(x: 1, y: 1)) { _ in }
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // A drag off the window gives the Mac a share's file as the Mac's own, by the names its folder holds, and the
    // others to copy once dropped. Explorer gives the names of a share's folders in capitals.
    @Test(.timeLimit(.minutes(1))) func dragsAShareFileByItsPathAndTheRestAsCopies() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/work/a/b.txt"] = Data("txt".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        let report = GuestDraggedFile(path: "C:\\Users\\dat\\Desktop\\report.pdf", isFolder: false, count: 1, bytes: 3)
        machine.guest.dragged = [
            GuestDraggedFile(path: "z:\\WORK\\A\\b.txt", isFolder: false, count: 1, bytes: 3), report,
        ]

        let dragged = try await runner.dragOut(at: DisplayPoint(x: 799, y: 300))

        #expect(machine.guest.takes == [DisplayPoint(x: 799, y: 300)])
        #expect(
            dragged == [
                DraggedFile(name: "b.txt", isFolder: false, source: .mac(path: "/Users/dat/work/a/b.txt")),
                DraggedFile(name: "report.pdf", isFolder: false, source: .guest(report)),
            ])
        #expect(try await runner.dragOut(at: DisplayPoint(x: 799, y: 300)).isEmpty, "nothing drags files now")
        machine.finish(with: .stopped)
        await run.value
    }

    // What would be copied stays within the clipboard's limits; a share's files are not copied.
    @Test(.timeLimit(.minutes(1))) func refusesADragPastTheClipboardsLimits() async throws {
        let files = FakeHostFileSystem()
        files.addFolder("/Users/dat/work/big")
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        let big = ClipboardLimits.maximumFileBytes + 1
        machine.guest.dragged = [GuestDraggedFile(path: "Z:\\work\\big", isFolder: true, count: 5, bytes: big)]
        #expect(try await runner.dragOut(at: DisplayPoint(x: 0, y: 0)).count == 1)

        machine.guest.dragged = [GuestDraggedFile(path: "C:\\big", isFolder: true, count: 5, bytes: big)]
        await #expect {
            _ = try await runner.dragOut(at: DisplayPoint(x: 0, y: 0))
        } throws: { error in
            if case .clipboardLeftOut = error as? ServiceError { true } else { false }
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // Packed in the guest as the user, unpacked beside where the person dropped it, then moved there.
    @Test(.timeLimit(.minutes(1))) func copiesADraggedFileToWhereItWasDropped() async throws {
        let files = FakeHostFileSystem()
        let (runner, machine, run, _) = try await shareMachine(files: files)
        try await eventually { await runner.agentStatus().guest != nil }
        let report = GuestDraggedFile(path: "C:\\Users\\dat\\Desktop\\report.pdf", isFolder: false, count: 1, bytes: 7)

        try await runner.copyDragged(report, to: "/Users/dat/Downloads/report.pdf") { _ in }

        let command = try #require(machine.guest.commands.last)
        #expect(
            command.arguments == ["osmates-agent", "archive", "create", "-C", "C:\\Users\\dat\\Desktop", "report.pdf"])
        #expect(command.runsOnDesktop)
        let moved = try #require(files.moved.first)
        #expect(moved.to == "/Users/dat/Downloads/report.pdf")
        let partial = URL(filePath: moved.from).deletingLastPathComponent().path
        #expect(partial.hasPrefix("/Users/dat/Downloads/.") && partial.hasSuffix(".partial"))
        #expect(files.removed == [partial], "the hidden folder goes")
        #expect(files.fromGuest.map(\.path) == [partial])
        #expect(files.fromGuest.map(\.unpacking) == [.items(["report.pdf"])])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func takesNoDragOnOtherGuests() async throws {
        var linux = spec
        linux.display = DisplaySpec(width: 800, height: 600)
        linux.guestSystem = .linux
        let (runner, machine, run, _) = try await runningMachine(linux)
        await #expect(throws: ServiceError.self) {
            _ = try await runner.dragOut(at: DisplayPoint(x: 1, y: 1))
        }
        #expect(machine.guest.takes.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    static let macOSStaging = "/private/var/folders/x1/T/OSMates Clipboard"

    // macOS begins a drag only at a press: once the helper's window waits under the point, the host presses there,
    // moves a step aside and back, and lets go, all in its input turn; a share's file goes by its mount point's path.
    @Test(.timeLimit(.minutes(1))) func dropsInAMacOSGuestAtTheHostsPress() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/report.pdf"] = Data("pdf".utf8)
        files[file: "/Users/dat/work/a.txt"] = Data("a".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files, system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.dropEffect = .copy
        let point = DisplayPoint(x: 500, y: 300)
        let performed = machine.performed.count

        let effect = try await runner.drop(["/Users/dat/report.pdf", "/Users/dat/work/a.txt"], at: point) { _ in }

        #expect(effect == .copy)
        #expect(machine.guest.readies == 1)
        let paths = try #require(machine.guest.drops.first?.paths)
        #expect(paths.count == 2)
        #expect(paths[0].hasPrefix(Self.macOSStaging + "/") && paths[0].hasSuffix("/report.pdf"))
        #expect(paths[1] == "/Volumes/osmates/work/a.txt")
        let aside = DisplayPoint(x: 496, y: 300)
        #expect(
            Array(machine.performed.dropFirst(performed).prefix(5)) == [
                .move(to: point), .buttonDown(.left, at: point), .move(to: aside), .move(to: point),
                .buttonUp(.left, at: point),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    // No window waits: nothing presses the guest's button, and the drop fails.
    @Test(.timeLimit(.minutes(1))) func aMacOSDropWithoutItsWindowPressesNothing() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/report.pdf"] = Data("pdf".utf8)
        let (runner, machine, run, _) = try await shareMachine(files: files, system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.readyFails = true

        await #expect(throws: ServiceError.self) {
            _ = try await runner.drop(["/Users/dat/report.pdf"], at: DisplayPoint(x: 10, y: 10)) { _ in }
        }
        #expect(!machine.performed.contains { if case .buttonDown = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    // The helper refuses the drop itself before any window shows: its reason reaches the person, not the wait's.
    @Test(.timeLimit(.minutes(1))) func aMacOSDropTellsWhyItsHelperRefusedIt() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/work/a.txt"] = Data("a".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files, system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        let gone = ServiceError.guestRequestFailed("\"/Volumes/osmates/work/a.txt\" does not exist in the guest")
        machine.guest.dropRefusal = gone
        machine.guest.readyFails = true

        await #expect(throws: gone) {
            _ = try await runner.drop(["/Users/dat/work/a.txt"], at: DisplayPoint(x: 10, y: 10)) { _ in }
        }
        #expect(!machine.performed.contains { if case .buttonDown = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    // A locked screen answers the take with -32008 at once, while no window shows for the wait.
    @Test(.timeLimit(.minutes(1))) func aLockedMacOSGuestSaysSoForADragOut() async throws {
        let (runner, machine, run, _) = try await shareMachine(system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        machine.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: true)
        machine.guest.readyFails = true
        let nudges = Nudges()

        await #expect(throws: ServiceError.guestScreenLocked(machine: nil, user: "dat")) {
            _ = try await runner.dragOut(at: DisplayPoint(x: 799, y: 300)) { nudges.count += 1 }
        }
        #expect(await nudges.count == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's drag finds the helper's window at the edge once the pointer moves: the window's view moves it when
    // the window waits, and the files come as Windows' do.
    @Test(.timeLimit(.minutes(1))) func dragsOutOfAMacOSGuestOnceItsWindowWaits() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/dat/work/b.txt"] = Data("txt".utf8)
        let (runner, machine, run, _) = try await shareMachine(shares: [Self.work], files: files, system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        let report = GuestDraggedFile(path: "/Users/dat/Desktop/report.pdf", isFolder: false, count: 1, bytes: 3)
        machine.guest.dragged = [
            GuestDraggedFile(path: "/Volumes/osmates/work/b.txt", isFolder: false, count: 1, bytes: 3), report,
        ]
        let nudges = Nudges()

        let dragged = try await runner.dragOut(at: DisplayPoint(x: 799, y: 300)) { nudges.count += 1 }

        #expect(await nudges.count == 1)
        #expect(machine.guest.readies == 1)
        #expect(machine.guest.takes == [DisplayPoint(x: 799, y: 300)])
        #expect(
            dragged == [
                DraggedFile(name: "b.txt", isFolder: false, source: .mac(path: "/Users/dat/work/b.txt")),
                DraggedFile(name: "report.pdf", isFolder: false, source: .guest(report)),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func copiesAFileDraggedOutOfAMacOSGuest() async throws {
        let files = FakeHostFileSystem()
        let (runner, machine, run, _) = try await shareMachine(files: files, system: .macOS)
        try await eventually { await runner.agentStatus().guest != nil }
        let report = GuestDraggedFile(path: "/Users/dat/Desktop/report.pdf", isFolder: false, count: 1, bytes: 7)

        try await runner.copyDragged(report, to: "/Users/dat/Downloads/report.pdf") { _ in }

        let command = try #require(machine.guest.commands.last)
        #expect(command.arguments == ["osmates-agent", "archive", "create", "-C", "/Users/dat/Desktop", "report.pdf"])
        #expect(command.runsOnDesktop)
        #expect(files.moved.first?.to == "/Users/dat/Downloads/report.pdf")
        #expect(files.fromGuest.map(\.unpacking) == [.items(["report.pdf"])])
        machine.finish(with: .stopped)
        await run.value
    }
}

@MainActor final class Nudges {
    var count = 0
}

import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The guest's clipboard through the runner (ADR-0045): pastes, live settings, and osmatesd's chunked requests.
extension VirtualMachineRunnerTests {
    func clipboardMachine(
        sharing: ClipboardSharing = .both, pasteboard: FakeHostPasteboard = FakeHostPasteboard(),
        files: FakeHostFileSystem = FakeHostFileSystem()
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.guestSystem = .windows
        spec.clipboard = sharing
        spec.display = DisplaySpec(width: 800, height: 600)
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(heartbeatInterval: .milliseconds(20)),
            guestAgents: .success(FakeGuestAgent.packages),
            clipboardHost: ClipboardHost(
                pasteboard: pasteboard, files: files, folder: "/tmp/OSMates Clipboard/\(spec.id)"))
        engine.prepareGuest = { $0.identity = FakeGuestAgent.identity(system: .windows) }
        let made = engine.machines.count
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    @Test func pastesThroughTheStagedClipboard() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, _) = try await runningMachine(spec)

        try await runner.perform([.paste("a\nb")], by: .agent)

        #expect(machine.guest.clipboardSets.map(\.origin) == [.host])
        #expect(machine.guest.clipboardSets.first?.content == ClipboardContent(text: "a\nb"))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func pastesFromTheMacThroughTheWindow() async throws {
        let (runner, machine, run, _) = try await clipboardMachine()
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }

        await runner.paste(PastedContent(content: ClipboardContent(text: "a\nb"), isConcealed: false, changeCount: 3))

        #expect(machine.guest.clipboardSets.map(\.content.text) == ["a\r\nb"])
        #expect(machine.guest.clipboardSets.map(\.origin) == [.mac])
        #expect(machine.performed == [.press(Keystroke(.v, modifiers: [.control]))])
        machine.finish(with: .stopped)
        await run.value
    }

    // What the heartbeat sees of the screen: Windows keeps the clipboard from the agent while it is locked.
    @Test func reportsALockedScreen() async throws {
        let (runner, machine, run, _) = try await clipboardMachine()
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }

        machine.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: true)

        try await eventually { await runner.clipboardStatus().channel == .locked(user: "me") }
        machine.guest.session = GuestSessionState(isGraphical: true, user: "me", isLocked: false)
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        machine.finish(with: .stopped)
        await run.value
    }

    // From its look at the guest's clipboard to its shortcut, as a paste of the host's tools does (ADR-0035).
    @Test func aPasteFromTheMacHoldsTheInputTurn() async throws {
        let files = FakeHostFileSystem()
        files[file: "/Users/me/a.txt"] = Data("a".utf8)
        let (runner, machine, run, _) = try await clipboardMachine(files: files)
        try await eventually { await runner.clipboardStatus().channel == .ready(user: "me") }
        machine.guest.endless = ["osmates-agent"]

        let paste = Task {
            await runner.paste(
                PastedContent(
                    content: ClipboardContent(files: ["/Users/me/a.txt"]), isConcealed: false, changeCount: 3))
        }
        try await eventually { machine.guest.clipboardSets.count == 1 }
        let agent = Task { try await runner.perform([.paste("typed")], by: .agent) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.clipboardSets.count == 1, "the agent's paste waits while the files copy")

        try await machine.guest.signalProcess(try #require(machine.guest.startedProcesses.first), with: .kill)
        await paste.value
        try await agent.value
        #expect(machine.guest.clipboardSets.map(\.origin) == [.mac, .host])
        #expect(machine.performed == [.press(Keystroke(.v, modifiers: [.control]))])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func appliesSettingChangesLive() async throws {
        let pasteboard = FakeHostPasteboard()
        let (runner, machine, run, _) = try await clipboardMachine(sharing: .off, pasteboard: pasteboard)
        #expect(await runner.clipboardStatus() == ClipboardStatus(sharing: .off, channel: .off))

        try await runner.apply(.clipboard(.toMac))
        await runner.windowBecameKey()
        // The first watch notes what the guest holds, which does not cross; the second waits for a change.
        try await eventually { machine.guest.clipboardWatches >= 2 }
        machine.guest.copyInGuest(ClipboardContent(text: "carried"))

        try await eventually { pasteboard.writes.count == 1 }
        #expect(await runner.clipboardStatus().sharing == .toMac)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func servesChunkedClipboardRequests() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        machine.guest.copyInGuest(ClipboardContent(text: "hello"))

        guard case .clipboardState(let state) = try await runner.guest(.clipboardState) else {
            throw ServiceError.controlFailed("no state")
        }
        let reply = try await runner.guest(.readClipboard(part: .text, sequence: state.sequence, offset: 1, length: 3))
        _ = try await runner.guest(.stageClipboard(stage: 7, offset: 2, total: 4, data: Data("ok".utf8)))
        _ = try await runner.guest(.stageClipboard(stage: 7, offset: 0, total: 4, data: Data("is".utf8)))
        let set = try await runner.guest(
            .setClipboard(ClipboardSet(stage: 7, text: ClipboardRange(offset: 0, length: 4))))

        #expect(
            reply == .clipboardChunk(ClipboardChunk(total: 5, digest: state.text?.digest ?? "", data: Data("ell".utf8)))
        )
        #expect(machine.guest.clipboardSets.last?.content == ClipboardContent(text: "isok"))
        #expect(set == .clipboardSequence(machine.guest.clipboardSequence))
        await #expect(throws: ServiceError.clipboardChanged) {
            _ = try await runner.guest(.readClipboard(part: .files, sequence: state.sequence, offset: 0, length: 3))
        }
        await #expect(throws: ServiceError.self) {
            _ = try await runner.guest(
                .setClipboard(ClipboardSet(stage: 8, text: ClipboardRange(offset: 0, length: 1))))
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func withholdsMacAndConcealedContent() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        _ = try await machine.guest.setClipboard(ClipboardContent(text: "pasted"), origin: .mac, concealed: false)

        guard case .clipboardState(let state) = try await runner.guest(.clipboardState) else {
            throw ServiceError.controlFailed("no state")
        }
        #expect(state.origin == .mac && state.text == GuestClipboardState.Text(bytes: 0, digest: nil))
        await #expect(throws: ServiceError.clipboardWithheld("what was pasted from the Mac")) {
            _ = try await runner.guest(.readClipboard(part: .text, sequence: state.sequence, offset: 0, length: 3))
        }

        machine.guest.copyInGuest(ClipboardContent(text: "a password"), concealed: true)
        let concealed = machine.guest.clipboardSequence
        await #expect {
            _ = try await runner.guest(.readClipboard(part: .text, sequence: concealed, offset: 0, length: 3))
        } throws: { error in
            if case .clipboardWithheld = error as? ServiceError { true } else { false }
        }
        machine.finish(with: .stopped)
        await run.value
    }
}

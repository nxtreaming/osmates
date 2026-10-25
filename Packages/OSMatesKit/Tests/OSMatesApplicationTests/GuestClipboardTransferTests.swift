import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

@Suite(.timeLimit(.minutes(1))) struct GuestClipboardTransferTests {
    let control = FakeMachineControl()
    let supervisor = VirtualMachineSupervisor(
        networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
        hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: []), processIdentifier: 1, version: "1")

    func running() async throws -> VirtualMachineID {
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
        return spec.id
    }

    @Test func readsAPartFourChunksAtATime() async throws {
        let id = try await running()
        let text = String((0..<(ClipboardLimits.maximumChunk * 5 / 2)).map { _ in "aé".randomElement() ?? "a" })
        control.guest.copyInGuest(ClipboardContent(text: text))
        let state = try await supervisor.clipboardState(in: id)

        let data = try await supervisor.readClipboard(.text, of: state, in: id)
        let start = try await supervisor.readClipboard(.text, of: state, in: id, limit: 1000)

        #expect(data == Data(text.utf8))
        #expect(start == Data(text.utf8).prefix(1000))
    }

    @Test func checksTheDigest() async throws {
        let id = try await running()
        control.guest.copyInGuest(ClipboardContent(text: "abc"))
        var state = try await supervisor.clipboardState(in: id)
        state.text?.digest = String(repeating: "0", count: 64)

        await #expect(throws: ServiceError.self) { _ = try await supervisor.readClipboard(.text, of: state, in: id) }
        control.guest.copyInGuest(ClipboardContent(text: "abd"))
        let stale = try await supervisor.clipboardState(in: id)
        control.guest.copyInGuest(ClipboardContent(text: "abe"))
        await #expect(throws: ServiceError.clipboardChanged) {
            _ = try await supervisor.readClipboard(.text, of: stale, in: id)
        }
    }

    @Test func stagesAndSets() async throws {
        let id = try await running()
        let image = try ClipboardSyncTests.image(width: 3, height: 1)
        let text = String(repeating: "Việt Nam ", count: 100_000)

        let sequence = try await supervisor.setClipboard(
            ClipboardContent(text: text, image: image, files: ["C:\\a.txt"]), origin: .host, concealed: false, in: id)

        let set = try #require(control.guest.clipboardSets.last)
        #expect(set.sequence == sequence && set.origin == .host)
        #expect(set.content == ClipboardContent(text: text, image: image, files: ["C:\\a.txt"]))
    }

    @Test func withholdsWhatCameFromTheMac() async throws {
        let id = try await running()
        _ = try await control.guest.setClipboard(ClipboardContent(text: "secret"), origin: .mac, concealed: false)
        let state = try await supervisor.clipboardState(in: id)

        #expect(state.withholding != nil && state.text?.digest == nil)
        await #expect {
            _ = try await ServiceGuestClipboard(service: supervisor, machine: id).read(.text, of: state)
        } throws: { error in
            if case .clipboardWithheld = error as? ServiceError { true } else { false }
        }
    }
}

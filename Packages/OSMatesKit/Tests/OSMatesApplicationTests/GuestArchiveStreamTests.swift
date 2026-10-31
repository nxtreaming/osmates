import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

@Suite(.timeLimit(.minutes(1))) struct GuestArchiveStreamTests {
    let host = FakeHostFileSystem()

    func channel(_ guest: FakeGuestAgent, _ arguments: [String], takesInput: Bool = false) async throws
        -> AgentProcessChannel
    {
        AgentProcessChannel(
            agent: guest,
            process: try await guest.startProcess(
                GuestProcessRequest(arguments, takesInput: takesInput), id: GuestProcessID.makeProcess(), again: false
            ).process)
    }

    @Test func sendsAndReceivesAnArchive() async throws {
        let guest = FakeGuestAgent { command in
            GuestCommandResult(
                exitCode: 0, standardOutput: command.arguments.contains("-c") ? Data("an archive".utf8) : Data())
        }
        let into = try await channel(guest, ["tar", "-x", "-f", "-"], takesInput: true)
        let sent = try await GuestArchiveStream.send(
            try host.archive("/Users/dat/a", as: "a"), to: into, failure: "unpack"
        ) { _ in }
        #expect(guest.commands.last?.standardInput == Data("tar of /Users/dat/a as a".utf8))
        #expect(sent == 24)

        let from = try await channel(guest, ["tar", "-c", "-f", "-"])
        let received = try await GuestArchiveStream.receive(
            into: try host.extractFromGuest(into: "/out", .tree), from: from, failure: "pack"
        ) { _ in }
        #expect(received == 10)
        #expect(host.extracted(into: "/out") == Data("an archive".utf8))
        #expect(guest.releasedProcesses.count == 2)
    }

    @Test func stopsAtItsCap() async throws {
        let guest = FakeGuestAgent { _ in GuestCommandResult(exitCode: 0, standardOutput: Data(count: 100)) }
        let from = try await channel(guest, ["tar", "-c", "-f", "-"])

        await #expect {
            _ = try await GuestArchiveStream.receive(
                into: try host.extractFromGuest(into: "/out", .tree), from: from, limit: 10, failure: "pack"
            ) { _ in }
        } throws: { error in
            String(describing: error).contains("passed 10 bytes")
        }
        #expect(host.extracted(into: "/out") == nil, "nothing is kept")
    }

    @Test func reportsWhatTheGuestsTarSaid() async throws {
        let guest = FakeGuestAgent { _ in GuestCommandResult(exitCode: 2, standardError: Data("no such file".utf8)) }
        let from = try await channel(guest, ["tar", "-c", "-f", "-"])

        await #expect(throws: ServiceError.guestRequestFailed("The guest's tar could not pack: no such file")) {
            _ = try await GuestArchiveStream.receive(
                into: try host.extractFromGuest(into: "/out", .tree), from: from,
                failure: "The guest's tar could not pack"
            ) { _ in }
        }
    }

    // The Mac's tar fails to write once the guest stops reading, and the guest says why it stopped.
    @Test func reportsWhatTheGuestSaidWhenItStopsReading() async throws {
        struct Unfinished: HostByteSource {
            func read(upTo count: Int) async throws -> Data? { nil }
            func finish() async throws -> String { throw ServiceError.controlFailed("tar: Write error") }
            func cancel() async {}
        }
        let guest = FakeGuestAgent { _ in GuestCommandResult(exitCode: 1, standardError: Data("con is refused".utf8)) }
        let into = try await channel(guest, ["osmates-agent", "archive", "extract", "C:\\x"], takesInput: true)

        await #expect(throws: ServiceError.guestRequestFailed("unpack: con is refused")) {
            _ = try await GuestArchiveStream.send(Unfinished(), to: into, failure: "unpack") { _ in }
        }
    }

    @Test func killsTheProcessOnCancel() async throws {
        let guest = FakeGuestAgent()
        guest.endless = ["tar"]
        let from = try await channel(guest, ["tar", "-c", "-f", "-"])
        let receiving = Task {
            try await GuestArchiveStream.receive(
                into: try host.extractFromGuest(into: "/out", .tree), from: from, failure: "pack"
            ) {
                _ in
            }
        }
        try await Task.sleep(for: .milliseconds(50))

        receiving.cancel()

        await #expect(throws: CancellationError.self) { try await receiving.value }
        // Releasing a process kills what still runs of it (ADR-0032).
        #expect(guest.releasedProcesses == [from.process])
    }
}

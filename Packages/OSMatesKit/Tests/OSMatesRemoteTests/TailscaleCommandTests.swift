import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesRemote

// Tailscale's command, with a script in its place: only a command that isn't installed is no Tailscale, and only its
// words for a daemon it can't reach are no tailnet; any other failure keeps the command, its status and its words
// (ADR-0244).
@Suite(.timeLimit(.minutes(1))) final class TailscaleCommandTests {
    let root: URL
    static let site = TailnetName("studio.tail1234.ts.net")!

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-tailscale-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func tailscale(_ body: String) throws -> (TailscaleCommand, String) {
        let script = root.appending(path: "tailscale")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (TailscaleCommand(executable: { script }), script.path)
    }

    @Test func aCommandThatIsNotInstalledIsNoTailscale() async {
        await #expect(throws: TailnetProblem.noTailscale) { try await TailscaleCommand(executable: { nil }).status() }
    }

    @Test func aCommandThatCannotStartIsNotNoTailscale() async {
        let gone = root.appending(path: "gone")
        await #expect {
            try await TailscaleCommand(executable: { gone }).status()
        } throws: { error in
            guard case TailnetProblem.commandFailed(let words) = error else { return false }
            return words.hasPrefix("\(gone.path) status --json could not start: ")
        }
    }

    @Test func aDaemonTheCommandCannotReachIsNoTailnet() async throws {
        let (command, _) = try tailscale(
            """
            echo 'Failed to connect to local Tailscale daemon for /localapi/v0/status; not running? \
            Error: dial unix /var/run/tailscaled.socket: connect: no such file or directory' >&2
            exit 1
            """)
        await #expect(throws: TailnetProblem.notConnected) { try await command.status() }
    }

    @Test func anyOtherFailureOfStatusKeepsItsWords() async throws {
        let (command, path) = try tailscale("echo 'panic: runtime error' >&2\nexit 2")
        await #expect(
            throws: TailnetProblem.commandFailed("\(path) status --json exited with status 2: panic: runtime error")
        ) {
            try await command.status()
        }
    }

    // `cert` prints the key on standard output, which no failure quotes.
    @Test func aCertificateFailureSaysWhyWithoutTheKey() async throws {
        let (command, path) = try tailscale(
            "echo '-----BEGIN PRIVATE KEY-----'\necho 'cert: HTTPS is not enabled' >&2\nexit 1")
        await #expect(
            throws: TailnetProblem.certificate(
                "\(path) cert --cert-file - --key-file - \(Self.site.rawValue) exited with status 1: "
                    + "cert: HTTPS is not enabled")
        ) {
            _ = try await command.certificate(for: Self.site)
        }
    }

    @Test func aFunnelTheCommandRefusesSaysHow() async throws {
        let (command, path) = try tailscale("exit 1")
        await #expect(
            throws: CloudProblem.funnel(
                "\(path) funnel --bg --yes --tcp=8443 tcp://127.0.0.1:7333 exited with status 1.")
        ) {
            try await command.add(FunnelRecord(name: Self.site, port: 8443, forward: "127.0.0.1:7333"))
        }
    }
}

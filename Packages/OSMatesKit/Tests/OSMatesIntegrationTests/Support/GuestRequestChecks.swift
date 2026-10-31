import Foundation
import OSMatesDomain
import Testing

// ADR-0131's guest-requests checks on a machine of the Windows or macOS suite: refused while off, then a snapshot, a
// revert to it and a restart, each asked for by the account at the screen with `osmates-agent host`.
struct GuestRequestChecks {
    let environment: IntegrationEnvironment
    let name: String
    // The command line that runs `osmates-agent host <verb>` as the account at the screen, found on its PATH.
    let host: (String) -> (arguments: [String], options: [String])
    // Writes the marker as the system, and says whether it is there.
    let mark: [String]
    let marked: [String]
    // Changes with each boot.
    let boot: [String]
    let bootTimeout: Duration
    // Waits until the account at the screen can run `host` again after a boot.
    let afterBoot: () async throws -> Void

    func run(_ verb: String) throws -> (code: Int32?, output: String) {
        let (arguments, options) = host(verb)
        let result = try environment.exec(name, arguments, options: options)
        let output = String(decoding: result.standardOutput + result.standardError, as: UTF8.self)
        return (result.exitCode, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func snapshots() throws -> [SnapshotRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            [SnapshotDetails].self,
            from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
        ).map(\.record)
    }

    func checks(snapshot: String) async throws {
        _ = environment.failure(["agents", "revoke", "guest", "--vm", name])
        defer {
            _ = environment.failure(["agents", "revoke", "guest", "--vm", name])
            let taken = (try? snapshots())?.filter { [.guest, .beforeGuestRevert].contains($0.origin.kind) } ?? []
            for record in taken {
                _ = environment.failure(["snapshot", "delete", name, record.id.uuidString])
            }
        }

        let off = try run("snapshot --name \(snapshot)")
        #expect(off.code == 1 && off.output.contains("Programs in This Machine"), "\(off)")
        #expect(off.output.contains("osmates agents allow guest --vm \(name)"), "\(off.output)")

        try environment.run(
            environment.cli, "agents", "allow", "guest", "--vm", name, "--scope", "snapshots", "--for", "always")
        let taken = try run("snapshot --name \(snapshot)")
        #expect(taken.code == 0 && taken.output.contains(snapshot), "\(taken)")
        let record = try #require(try snapshots().first { $0.name == snapshot && $0.origin.kind == .guest })

        _ = try environment.guestOutput(name, mark)
        let reverting = try run("revert \(snapshot)")
        #expect(reverting.code == 0 && reverting.output.contains("Reverting"), "\(reverting)")
        let reverted = try await environment.eventually(timeout: .seconds(600), every: .seconds(5)) {
            (try? environment.guestOutput(name, marked)) == "absent"
        }
        #expect(reverted, "the marker after the revert")
        try await afterBoot()
        let status = try run("status --json")
        #expect(status.code == 0 && status.output.contains("guest"), "\(status)")
        #expect(status.output.lowercased().contains(record.id.uuidString.lowercased()), "\(status.output)")
        let trail = try environment.run(environment.cli, "audit", "show", name, "--json")
        #expect(trail.contains("guest.revert") && trail.contains("guestProcess"))
        #expect(try snapshots().contains { $0.origin == .beforeGuestRevert(target: snapshot) })

        let before = try environment.guestOutput(name, boot)
        let restarting = try run("restart")
        #expect(restarting.code == 0 && restarting.output.contains("Restarting"), "\(restarting)")
        let restarted = try await environment.eventually(timeout: bootTimeout, every: .seconds(5)) {
            guard let after = try? environment.guestOutput(name, boot) else { return false }
            return after != before
        }
        #expect(restarted, "a new boot after the restart")
        try await afterBoot()
        #expect(try run("status").output.contains("Restarted at"))
    }
}

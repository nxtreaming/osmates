import Foundation
import OSMatesDomain
import Testing

// Programs in a library Linux machine ask for its snapshots, reverts and restarts with `osmates-agent host` once the
// person allows it (ADR-0131). OSMATES_GUEST_REQUESTS_IMAGE picks the image, debian-13 by default; fedora-44 runs
// the commands through `osmates ssh`, so that they come from a login's SELinux domain.
extension IntegrationTests {
    @Suite(.serialized) struct GuestRequests {
        let environment = IntegrationEnvironment.current

        static var image: String {
            IntegrationEnvironment.setting("OSMATES_GUEST_REQUESTS_IMAGE") ?? "debian-13"
        }

        struct Machine {
            let environment: IntegrationEnvironment
            let name: String
            let account: String

            // The command's exit status and what it printed, as the machine's account runs it.
            func host(_ arguments: String, sudo: Bool = true) throws -> (code: Int, output: String) {
                let command = (sudo ? "sudo " : "") + "osmates-agent host \(arguments) 2>&1; echo \"rc=$?\""
                let output: String
                if GuestRequests.image.hasPrefix("fedora") {
                    output = try environment.osmatesSSH(name, user: account, command)
                } else {
                    output = try environment.guestOutput(name, options: ["--user", account], "sh", "-c", command)
                }
                let code = try #require(output.firstMatch(of: /rc=(\d+)\s*$/).flatMap { Int($0.1) }, "\(output)")
                return (code, String(output.prefix(upTo: output.range(of: "rc=", options: .backwards)!.lowerBound)))
            }

            func root(_ command: String) throws -> String {
                try environment.guestOutput(name, "sh", "-c", command)
            }

            func status() throws -> [String: Any] {
                let (code, output) = try host("status --json")
                #expect(code == 0, "\(output)")
                return try #require(
                    JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], "\(output)")
            }

            func snapshots() throws -> [SnapshotRecord] {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(
                    [SnapshotDetails].self,
                    from: Data(environment.run(environment.cli, "snapshot", "list", name, "--json").utf8)
                ).map(\.record)
            }

            func events() throws -> [String] {
                try environment.events(of: name)
            }

            // Nil while the machine is stopped or its agent does not answer yet.
            func bootID() -> String? {
                try? root("cat /proc/sys/kernel/random/boot_id")
            }

            // The answer to a revert or a restart comes before the machine goes, so a check waits for its next boot.
            func bootsAgain(after boot: String) async throws -> Bool {
                try await environment.eventually(timeout: .seconds(300), every: .seconds(5)) {
                    guard let now = bootID(), now != boot else { return false }
                    return (try? environment.info(of: name).status.state) == .running
                }
            }
        }

        func machine(in environment: IntegrationEnvironment) throws -> Machine {
            let name = "it-guest-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", Self.image, "--memory", "2G", "--disk", "8G")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", "--no-window")
            let account = try #require(try environment.info(of: name).configuration?.account.user)
            return Machine(environment: environment, name: name, account: account)
        }

        func allow(_ machine: Machine) throws {
            try machine.environment.run(
                machine.environment.cli, "agents", "allow", "guest", "--vm", machine.name, "--scope", "snapshots",
                "--for", "always")
        }

        // Steps (a), (b), (c) and (e) of ADR-0131's group run; (b) on Debian only, where `vm exec` runs as the account.
        @Test(.timeLimit(.minutes(30)))
        func takesRevertsAndRestartsOnceAllowed() async throws {
            let environment = try #require(environment)
            let machine = try machine(in: environment)
            defer { environment.remove(machine.name) }

            // (a) Off: refused with how to turn it on; one counted event, no call by guest.
            let off = try machine.host("snapshot --name t1")
            #expect(off.code == 1 && off.output.contains("Programs in This Machine"), "\(off.output)")
            #expect(off.output.contains("osmates agents allow guest --vm \(machine.name)"))
            let stripped = try machine.status()
            #expect(stripped["result"].flatMap { ($0 as? [String: Any])?["allowed"] as? Bool } == false)
            #expect(!"\(stripped)".contains("t1"))
            // Refusals are counted and written once a minute.
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(5)) {
                    (try? machine.events())?.contains { $0.contains("refused: they may not ask") } == true
                })
            let trail = try environment.run(environment.cli, "audit", "show", machine.name, "--json")
            #expect(!trail.contains("\"guest.snapshot\""), "nothing written for a refused call")

            // (b) Without sudo.
            if !Self.image.hasPrefix("fedora") {
                let unprivileged = try machine.host("status", sudo: false)
                #expect(unprivileged.code == 1, "\(unprivileged.output)")
                #expect(unprivileged.output.contains("Only root can ask OSMates about this machine. Run it with sudo."))
            }

            // (c) Snapshot, marker, revert.
            try allow(machine)
            let taken = try machine.host("snapshot --name t1")
            #expect(taken.code == 0 && taken.output.contains("t1"), "\(taken.output)")
            let record = try #require(
                try machine.snapshots().first { $0.name == "t1" && $0.origin == .guest(account: "root") })
            _ = try machine.root("echo here > /root/marker && sync")
            let beforeRevert = try #require(machine.bootID())
            let reverting = try machine.host("revert t1")
            #expect(reverting.code == 0 && reverting.output.contains("Reverting"), "\(reverting.output)")
            #expect(try await machine.bootsAgain(after: beforeRevert), "the machine after the revert")
            #expect(try machine.root("test -e /root/marker && echo present || echo absent") == "absent")
            let status = try machine.status()
            let notice = "\(status)"
            #expect(
                notice.lowercased().contains(record.id.uuidString.lowercased()) && notice.contains("guest"), "\(notice)"
            )
            let records = try environment.auditRecords(of: machine.name)
            let call = try #require(records.first { $0.type == .call && $0.op == "guest.revert" })
            #expect(call.by?.kind == .guest && call.by?.client == "root" && call.by?.session == nil)
            #expect(call.detail["guestProcess"] != nil)
            #expect(records.contains { $0.type == .result && $0.ref == call.seq && $0.outcome?.result == .ok })
            #expect(try machine.snapshots().contains { $0.origin == .beforeGuestRevert(target: "t1") })

            // (e) Restart: a new boot, the notice names it. That it starts without a window, as it ran, only
            // VirtualMachineSupervisorGuestTests.aRestartKeepsTheRunsWindowAndNetworkChoice checks.
            let boot = try #require(machine.bootID())
            let restarting = try machine.host("restart")
            #expect(restarting.code == 0, "\(restarting.output)")
            #expect(try await machine.bootsAgain(after: boot), "a new boot after the restart")
            #expect(try machine.host("status").output.contains("Restarted at"))

            if Self.image.hasPrefix("fedora") {
                let denials = try machine.root(
                    "command -v ausearch > /dev/null || exit 1; ausearch -m avc -ts recent 2>&1 | grep -c osmates-agent || true"
                )
                #expect(denials.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "\(denials)")
            }
        }

        // Steps (d), (f), (g) and (h), on Debian.
        @Test(.enabled(if: !GuestRequests.image.hasPrefix("fedora")), .timeLimit(.minutes(40)))
        func waitsLimitsAndKeepsThePersonsSnapshots() async throws {
            let environment = try #require(environment)
            let machine = try machine(in: environment)
            defer { environment.remove(machine.name) }
            try allow(machine)

            // (d) A program waiting in its memory snapshot comes back with 3 once the person reverts to it. In a
            // session of its own: vm exec's end takes its process group with it (ADR-0032).
            _ = try machine.root(
                "setsid -f sh -c 'osmates-agent host snapshot --memory --name m1 > /run/m1.out 2>&1; echo $? > /run/m1.rc'"
                    + " > /dev/null 2>&1 < /dev/null")
            try #require(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                    (try? machine.root("cat /run/m1.rc 2>/dev/null || true")) == "0"
                }, "step (d): the guest's memory snapshot m1: \((try? machine.root("cat /run/m1.out")) ?? "")")
            try environment.run(environment.cli, "snapshot", "revert", machine.name, "m1")
            // The memory comes back with the caller still waiting; the revert's notice ends it with 3.
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(2)) {
                    (try? machine.root("cat /run/m1.rc 2>/dev/null || true")) == "3"
                }, "step (d): \((try? machine.root("cat /run/m1.rc /run/m1.out")) ?? "no answer")")
            #expect(try machine.root("cat /run/m1.out").contains("m1"))

            // (f) The 11th and 12th in a minute.
            try await Task.sleep(for: .seconds(65))
            let codes = try machine.root(
                "for i in $(seq 12); do osmates-agent host status > /dev/null 2>&1; echo $?; done"
            )
            .split(separator: "\n").map(String.init)
            #expect(Array(codes.suffix(2)) == ["1", "1"], "\(codes)")
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(5)) {
                    (try? machine.events())?.contains { $0.contains("more than 10 a minute") } == true
                })

            // (g) A session's lease refuses a revert and lets a snapshot through.
            try await Task.sleep(for: .seconds(60))
            try environment.allowAgents(on: machine.name)
            let session = try MCPSession(environment: environment, machine: machine.name)
            _ = try session.call("control_acquire", ["vm": machine.name])
            let held = try machine.host("revert m1")
            #expect(held.code == 1 && held.output.contains("drives \(machine.name) now"), "\(held.output)")
            #expect(try machine.host("snapshot --name during").code == 0)
            _ = try session.call("control_release", ["vm": machine.name])
            session.close()

            // (h) Keep 2: the person's save before their revert stays through three of the guest's.
            try environment.run(environment.cli, "snapshot", "auto", machine.name, "--keep", "2")
            try environment.run(environment.cli, "snapshot", "create", machine.name, "--name", "p1")
            try environment.run(environment.cli, "snapshot", "revert", machine.name, "p1")
            let personsSave = try #require(try machine.snapshots().last { $0.origin.kind == .beforeRevert })
            #expect(try machine.host("snapshot --name t1").code == 0)
            for _ in 0..<3 {
                let boot = try #require(machine.bootID())
                let reverting = try machine.host("revert t1")
                #expect(reverting.code == 0, "\(reverting.output)")
                #expect(try await machine.bootsAgain(after: boot), "the machine after the revert")
            }
            let after = try machine.snapshots()
            #expect(after.contains { $0.id == personsSave.id })
            #expect(after.filter { $0.origin.kind == .beforeGuestRevert }.count == 2)
        }
    }
}

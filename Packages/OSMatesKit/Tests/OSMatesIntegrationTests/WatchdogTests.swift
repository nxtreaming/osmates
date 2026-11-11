import Foundation
import OSMatesDomain
import Testing

// ADR-0158 on a library Debian 13 machine, its agent stopped with SIGSTOP; a Debug build for TestNoticeLog.
extension IntegrationTests {
    @Suite(.serialized) struct Watchdog {
        let environment = IntegrationEnvironment.current

        // Two seconds from now, from a program the agent does not wait for; `seconds` later it continues.
        static func stopsTheAgent(for seconds: Int? = nil) -> String {
            let stop = "sleep 2; p=$(systemctl show -p MainPID --value osmates-agent); kill -STOP $p"
            return seconds.map { stop + "; sleep \($0); kill -CONT $p" } ?? stop
        }

        func bootID(of machine: String) throws -> String {
            try environment?.guestOutput(machine, "cat", "/proc/sys/kernel/random/boot_id") ?? ""
        }

        func watchdogCalls(of machine: String) throws -> [AuditRecord] {
            try environment?.auditRecords(of: machine).filter {
                $0.type == .call && $0.by?.kind == .osmatesd && $0.by?.session == "watchdog"
            } ?? []
        }

        func machine(_ prefix: String) throws -> String {
            let environment = try #require(environment)
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            return name
        }

        @Test(.timeLimit(.minutes(45))) func restartsAHungGuestAndLeavesItStoppedTheFourthTime() async throws {
            let environment = try #require(environment)
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let log = environment.workDirectory.appending(path: "watchdog-\(UUID().uuidString).jsonl")
            try await IntegrationEnvironment.quitTheApp()
            try environment.writeDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog", log.path)
            defer {
                environment.deleteDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog")
                if let text = try? String(contentsOf: log, encoding: .utf8) {
                    Attachment.record(text, named: "notices.jsonl")
                }
                try? FileManager.default.removeItem(at: log)
            }
            let name = try machine("watchdog")
            defer { environment.remove(name) }
            let id = try environment.info(of: name).status.id
            #expect(try environment.info(of: name).configuration?.watchdog == nil, "off by default")

            let set = try environment.run(environment.cli, "vm", "set", name, "--watchdog")
            #expect(set.contains("Restarts when its guest agent doesn't answer for 3 minutes"), "\(set)")
            #expect(try environment.info(of: name).configuration?.watchdog == true)
            let described = try environment.run(environment.cli, "vm", "info", name)
            #expect(described.contains("the fourth time it stays stopped"), "\(described)")
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")

            // Three restarts, each about 3 minutes after the agent stopped, each a new boot.
            for round in 1...3 {
                // A still screen makes the hang event come, whose notice the watchdog's machine does not get.
                try environment.stillsTheConsole(of: name)
                let boot = try bootID(of: name)
                let mark = try environment.lastEvent(of: name)
                try environment.run(
                    environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", Self.stopsTheAgent())
                let stopped = Date.now
                #expect(
                    try await environment.eventually(timeout: .seconds(260), every: .seconds(2)) {
                        try environment.event(
                            "so its watchdog restarts it: restart \(round) of 3 in an hour", of: name, after: mark)
                            != nil
                    }, "restart \(round)")
                let waited = Date.now.timeIntervalSince(stopped)
                #expect((176...220).contains(waited), "restart \(round) came \(waited) s after the stop")
                #expect(
                    try await environment.eventually(timeout: .seconds(300), every: .seconds(5)) {
                        let now = try bootID(of: name)
                        return !now.isEmpty && now != boot
                    }, "restart \(round) booted the guest again")
                #expect(try environment.info(of: name).status.state == .running)
            }
            let restarts = try watchdogCalls(of: name)
            #expect(restarts.map(\.op) == ["restartMachine", "restartMachine", "restartMachine"])
            #expect(restarts.compactMap { $0.detail["restartsInHour"] } == [1, 2, 3])
            #expect(restarts.allSatisfy { $0.machine?.id == id })
            let results = try environment.auditRecords(of: name).filter {
                $0.type == .result && restarts.map(\.seq).contains($0.ref ?? 0)
            }
            #expect(results.map(\.outcome?.result) == [.ok, .ok, .ok])

            // The fourth time within the hour it stops the machine and leaves it stopped, with a notice.
            try environment.stillsTheConsole(of: name)
            let mark = try environment.lastEvent(of: name)
            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", Self.stopsTheAgent())
            #expect(
                try await environment.eventually(timeout: .seconds(420), every: .seconds(2)) {
                    try environment.event("its watchdog left it stopped", of: name, after: mark) != nil
                })
            #expect(try environment.event("so its watchdog restarts it", of: name, after: mark) == nil)
            #expect(try environment.info(of: name).status.state == .stopped)
            let stop = try #require(try watchdogCalls(of: name).last)
            #expect(stop.op == "stop" && stop.detail["restartsInHour"] == 3)
            #expect(
                try await environment.eventually(timeout: .seconds(90)) {
                    IntegrationEnvironment.noticeLines(log).contains {
                        $0.id == NoticeID.watchdog(id).rawValue && $0.event == "post"
                    }
                })
            let post = try #require(
                IntegrationEnvironment.noticeLines(log).first {
                    $0.id == NoticeID.watchdog(id).rawValue && $0.event == "post"
                })
            #expect(post.title == "\(name) stopped responding")
            #expect(post.body?.hasPrefix("\(name)'s guest agent didn't answer for 3 minutes a fourth time") == true)
            #expect(post.thread == "machine-\(id)" && post.actions?.map(\.identifier) == ["start"])
            #expect(
                IntegrationEnvironment.noticeLines(log).allSatisfy { $0.id != NoticeID.hang(id).rawValue },
                "no hang notice for a machine whose watchdog restarts it")
            try await Task.sleep(for: .seconds(60))
            #expect(try environment.info(of: name).status.state == .stopped, "it stays stopped")

            try await IntegrationEnvironment.quitTheApp()
        }

        @Test(.timeLimit(.minutes(15))) func aMachineWithoutTheWatchdogOnlyGetsTheHungEvent() async throws {
            let environment = try #require(environment)
            // vm events prints the name on every line, so it must not hold the word the check looks for.
            let name = try machine("unwatched")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            try environment.stillsTheConsole(of: name)
            let boot = try bootID(of: name)
            let mark = try environment.lastEvent(of: name)

            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", Self.stopsTheAgent(for: 260))
            #expect(
                try await environment.eventually(timeout: .seconds(75)) {
                    try environment.event("the guest is not responding", of: name, after: mark) != nil
                })
            try await Task.sleep(for: .seconds(180))

            #expect(try environment.events(of: name, after: mark).allSatisfy { !$0.contains("watchdog") })
            #expect(try environment.info(of: name).status.state == .running)
            #expect(try watchdogCalls(of: name).isEmpty)
            // The agent continues 260 s after its stop, in the same boot.
            #expect(
                try await environment.eventually(timeout: .seconds(120), every: .seconds(5)) {
                    try bootID(of: name) == boot
                })
        }
    }
}

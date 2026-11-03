import AppKit
import Foundation
import OSMatesDomain
import Testing

// ADR-0110 and ADR-0149 on a Debian 13 machine while OSMates is quit; needs a Debug build for the Test* defaults.
extension IntegrationTests {
    @Suite(.serialized) struct Notices {
        let environment = IntegrationEnvironment.current
        static let daemon = IntegrationEnvironment.daemonLabel
        static let worker = "com.osmates.OSMates.Worker"

        // Stops the agent for `seconds`, two seconds from now, from a program the agent does not wait for.
        static func stopsTheAgent(for seconds: Int) -> String {
            "sleep 2; p=$(systemctl show -p MainPID --value osmates-agent); kill -STOP $p; sleep \(seconds); kill -CONT $p"
        }

        func lines(_ log: URL, _ id: NoticeID) -> [IntegrationEnvironment.NoticeLine] {
            IntegrationEnvironment.noticeLines(log).filter { $0.id == id.rawValue }
        }

        @Test(.timeLimit(.minutes(30))) func tellsWhatNobodyWatches() async throws {
            let environment = try #require(environment)
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let log = environment.workDirectory.appending(path: "notices-\(UUID().uuidString).jsonl")
            try await IntegrationEnvironment.quitTheApp()
            try environment.writeDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog", log.path)
            defer {
                environment.deleteDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog")
                environment.deleteDefault(Self.daemon, "TestLibraryFree")
                environment.deleteDefault(Self.worker, "TestMemoryAllowance")
                if let text = try? String(contentsOf: log, encoding: .utf8) {
                    Attachment.record(text, named: "notices.jsonl")
                }
                try? FileManager.default.removeItem(at: log)
            }

            // (a) A creation under 2 minutes says nothing and opens nothing.
            let name = "notices-\(UUID().uuidString.prefix(6).lowercased())"
            let creating = ContinuousClock.now
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            defer { environment.remove(name) }
            let id = try environment.info(of: name).status.id
            #expect(ContinuousClock.now - creating < .seconds(120), "the cached image makes it quick")
            try await Task.sleep(for: .seconds(30))
            #expect(lines(log, .ready(id)).isEmpty)
            #expect(IntegrationEnvironment.runningApps.isEmpty, "a quick creation opens no app")

            // (b) The agent stops; the machine pauses at the worker's report and resumes 60 s later, still silent.
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            try environment.stillsTheConsole(of: name)
            try await IntegrationEnvironment.quitTheApp()
            let mark = try environment.lastEvent(of: name)
            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", Self.stopsTheAgent(for: 300))
            let stopped = Date.now
            var frames: Set<FrameID> = []
            var undrawn: String?
            // A screen that keeps changing, or is not drawn, never counts as still (ADR-0071 point 5).
            #expect(
                try await environment.eventually(timeout: .seconds(75)) {
                    if let shown = try? environment.info(of: name).display {
                        frames.insert(shown.frame)
                        undrawn = shown.undrawn ?? undrawn
                    }
                    return try environment.event("the guest is not responding", of: name, after: mark) != nil
                }, "\(frames.count) frames in the wait, undrawn: \(undrawn ?? "never")")
            #expect(Date.now.timeIntervalSince(stopped) < 62, "within 60 s of the stop")
            try environment.run(environment.cli, "vm", "pause", name)
            try await Task.sleep(for: .seconds(60))
            let held = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "resume", name)
            let resumed = Date.now

            // Nothing until 100 s after the resume: the pause ended the wait.
            while Date.now.timeIntervalSince(resumed) < 100 {
                #expect(lines(log, .hang(id)).isEmpty)
                #expect(IntegrationEnvironment.runningApps.isEmpty, "no notice is due yet")
                try await Task.sleep(for: .seconds(2))
            }
            let again = try #require(
                try environment.dates(of: "the guest is not responding", of: name, after: held).first)
            let reported = again.timeIntervalSince(resumed)
            #expect((28...45).contains(reported), "reported again \(reported) s after the resume")

            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    lines(log, .hang(id)).contains { $0.event == "post" }
                })
            let post = try #require(lines(log, .hang(id)).first { $0.event == "post" })
            let due = post.date.timeIntervalSince(again)
            #expect((88...110).contains(due), "posted \(due) s after the second report")
            #expect((115...140).contains(post.date.timeIntervalSince(resumed)))
            #expect(post.hidden && !post.active, "osmatesd opened OSMates hidden and not in front")
            #expect(post.title == "\(name) Is Not Responding")
            #expect(post.body == "Its guest agent has not answered for 2 minutes and its screen has not changed.")
            #expect(post.thread == "machine-\(id)" && post.level == "active")
            #expect(post.actions?.isEmpty == true)

            // The agent continues 300 s after its stop; its answer withdraws the notice.
            #expect(
                try await environment.eventually(timeout: .seconds(240)) {
                    lines(log, .hang(id)).contains { $0.event == "withdraw" }
                })
            let answered = try #require(try environment.dates(of: "connected", of: name, after: held).first)
            let withdrawn = try #require(lines(log, .hang(id)).first { $0.event == "withdraw" })
            #expect(withdrawn.date.timeIntervalSince(answered) < 10)

            // (c) The volume's warning, from osmatesd's free space at its 15-second check.
            let low: UInt64 = 12 << 30
            try environment.writeDefault(Self.daemon, "TestLibraryFree", String(low), integer: true)
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    lines(log, .room).contains { $0.event == "post" }
                })
            let room = try #require(lines(log, .room).first { $0.event == "post" })
            #expect(room.title?.hasSuffix(" Is Almost Full") == true)
            #expect(room.body?.hasPrefix("\(low.formatted(.byteCount(style: .file))) free") == true)
            #expect(room.sound == true && room.thread == "volume")
            try environment.writeDefault(Self.daemon, "TestLibraryFree", String(UInt64(20) << 30), integer: true)
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    lines(log, .room).contains { $0.event == "withdraw" }
                })

            // (d) A 16 MiB allowance: over after three reads, back three reads after it goes (ADR-0149).
            let memoryMark = try environment.lastEvent(of: name)
            let small: UInt64 = 16 << 20
            try environment.run(
                URL(filePath: "/usr/bin/defaults"), "write", Self.worker, "TestMemoryAllowance", "-dict-add",
                id.description, String(small))
            let over = "over its \(MachineMemory.spoken(small)) budget"
            var overEvent: String?
            #expect(
                try await environment.eventually(timeout: .seconds(180), every: .seconds(5)) {
                    overEvent = try environment.events(of: name, after: memoryMark).first { $0.contains(over) }
                    return overEvent != nil
                })
            #expect(overEvent?.contains("OSMates' process for it takes ") == true, "\(overEvent ?? "none")")
            let described = try environment.run(environment.cli, "vm", "info", name)
            #expect(described.contains("Memory: OSMates' process for it takes "), "\(described)")
            #expect(described.contains("\(over). \(MachineMemory.giveItBack)"), "\(described)")
            #expect(described.contains("To shut down \(name): osmates vm stop \(name)"), "\(described)")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    lines(log, .memory(id)).contains { $0.event == "post" }
                })
            let memoryPost = try #require(lines(log, .memory(id)).first { $0.event == "post" })
            #expect(memoryPost.title == "\(name) Uses Too Much Memory")
            #expect(memoryPost.body?.hasSuffix(MachineMemory.giveItBack) == true, "\(memoryPost.body ?? "")")
            #expect(memoryPost.thread == "machine-\(id)" && memoryPost.sound != true)
            #expect(memoryPost.actions?.isEmpty == true)
            environment.deleteDefault(Self.worker, "TestMemoryAllowance")
            let back = "back within its \(MachineMemory.spoken(MemoryBudget.virtualizationAllowance)) budget"
            #expect(
                try await environment.eventually(timeout: .seconds(180), every: .seconds(5)) {
                    try environment.event(back, of: name, after: memoryMark) != nil
                })
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    lines(log, .memory(id)).contains { $0.event == "withdraw" }
                })

            // Nothing is read while no library machine runs.
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).status.state.isFinal
                })
            let roomLines = lines(log, .room).count
            try environment.writeDefault(Self.daemon, "TestLibraryFree", String(low), integer: true)
            try await Task.sleep(for: .seconds(30))
            #expect(lines(log, .room).count == roomLines)

            try await IntegrationEnvironment.quitTheApp()
        }
    }
}

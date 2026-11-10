import AppKit
import CoreGraphics
import Foundation
import OSMatesDomain
import Testing

// ADR-0170: a Debian 13 library machine on Virtualization.framework while the Mac is short of memory, hot, sleeps and
// changes its displays, which a Debug osmatesd's TestMemoryPressure and TestThermalState, and a Debug worker's
// TestHostSleep and TestScreenSize, feign for this suite alone. Nothing loads, heats or sleeps the Mac: the real
// sources are unit tested, and a display plugged in or a lid closed is the person's hand check. Run it with no other
// machine running; it needs a Debug build.
extension IntegrationTests {
    @Suite(.serialized) struct HostStress {
        let environment = IntegrationEnvironment.current
        static let daemon = IntegrationEnvironment.daemonLabel
        static let worker = "com.osmates.OSMates.Worker"
        static let defaults = URL(filePath: "/usr/bin/defaults")

        // Started, with its agent answering; the caller removes it.
        func machine(_ prefix: String, window: Bool, in environment: IntegrationEnvironment) throws -> (
            String, VirtualMachineID
        ) {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                "--display", "1280x800", timeout: .seconds(2700))
            try IntegrationEnvironment.run(
                environment.cli, ["vm", "start", name] + (window ? [] : ["--no-window"]) + ["--wait", "agent"])
            return (name, try environment.info(of: name).status.id)
        }

        // A change only: each feign ends at its calm value before its key goes.
        func feignMemory(_ level: MemoryPressureLevel, in environment: IntegrationEnvironment) throws {
            try environment.writeDefault(Self.daemon, "TestMemoryPressure", level.rawValue)
        }

        func feignHeat(_ level: ThermalLevel, in environment: IntegrationEnvironment) throws {
            try environment.writeDefault(Self.daemon, "TestThermalState", level.rawValue)
        }

        func feignScreen(_ size: String?, for id: VirtualMachineID, in environment: IntegrationEnvironment) throws {
            if let size {
                try environment.run(
                    Self.defaults, "write", Self.worker, "TestScreenSize", "-dict-add", id.description, size)
            } else {
                environment.deleteDefault(Self.worker, "TestScreenSize")
            }
        }

        func feignSleep(_ state: String, for id: VirtualMachineID, in environment: IntegrationEnvironment) throws {
            try environment.run(
                Self.defaults, "write", Self.worker, "TestHostSleep", "-dict-add", id.description, state)
        }

        // The calm values first, so that a running osmatesd takes them, then the keys.
        func forget(in environment: IntegrationEnvironment) {
            _ = try? feignMemory(.normal, in: environment)
            _ = try? feignHeat(.nominal, in: environment)
            environment.deleteDefault(Self.daemon, "TestMemoryPressure")
            environment.deleteDefault(Self.daemon, "TestThermalState")
            environment.deleteDefault(Self.worker, "TestScreenSize")
            environment.deleteDefault(Self.worker, "TestHostSleep")
        }

        // osmatesd's lines of the Mac's condition and of the schedule's waits since `date`.
        func hostLog(since date: Date, in environment: IntegrationEnvironment) throws -> [Substring] {
            try environment.run(
                URL(filePath: "/usr/bin/log"), "show", "--start", "@\(Int(date.timeIntervalSince1970.rounded(.down)))",
                "--style", "compact", "--predicate",
                "subsystem == \"com.osmates.OSMates\" AND category == \"host\" AND process == \"osmatesd\""
            ).split(separator: "\n")
        }

        func logs(_ text: String, since date: Date, in environment: IntegrationEnvironment) async throws -> Bool {
            try await environment.eventually(timeout: .seconds(20), every: .seconds(2)) {
                try hostLog(since: date, in: environment).contains { $0.contains(text) }
            }
        }

        // The worker's largest window on screen, in points; its overlays are smaller.
        static func window(of worker: Int32) -> CGRect? {
            let windows =
                CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            return windows.compactMap { window -> CGRect? in
                guard (window[kCGWindowOwnerPID as String] as? pid_t) == worker,
                    (window[kCGWindowLayer as String] as? Int) == 0,
                    let bounds = window[kCGWindowBounds as String] as? NSDictionary
                else { return nil }
                return CGRect(dictionaryRepresentation: bounds)
            }.max { $0.width * $0.height < $1.width * $1.height }
        }

        func shownSize(of name: String, in environment: IntegrationEnvironment) throws -> (Int, Int)? {
            try environment.info(of: name).display.map { ($0.width, $0.height) }
        }

        // (a) Critical memory pressure names the machine after 30 seconds, a shorter spell tells nothing, and the
        // notice goes once the Mac is back to normal; the machine runs on and its agent answers. A new osmatesd first,
        // so that no notice of an earlier run holds this one back for its half hour.
        @Test(.timeLimit(.minutes(30))) func lowMemoryNamesTheMachinesThatHoldIt() async throws {
            let environment = try #require(environment)
            try #require(try environment.virtualMachines().allSatisfy(\.state.isFinal), "no other machine runs")
            try environment.killDaemon()
            try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
            let log = environment.workDirectory.appending(path: "host-stress-\(UUID().uuidString).jsonl")
            try await IntegrationEnvironment.quitTheApp()
            try environment.writeDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog", log.path)
            defer {
                environment.deleteDefault(IntegrationEnvironment.appIdentifier, "TestNoticeLog")
                if let text = try? String(contentsOf: log, encoding: .utf8) {
                    Attachment.record(text, named: "notices.jsonl")
                }
                try? FileManager.default.removeItem(at: log)
            }
            defer { forget(in: environment) }
            let (name, _) = try machine("it-memory", window: false, in: environment)
            defer { environment.remove(name) }
            func lines() -> [IntegrationEnvironment.NoticeLine] {
                IntegrationEnvironment.noticeLines(log).filter { $0.id == NoticeID.hostMemory.rawValue }
            }

            let started = Date.now
            try feignMemory(.critical, in: environment)
            #expect(try await logs("memory pressure critical", since: started, in: environment), "osmatesd took it")
            try await Task.sleep(for: .seconds(10))
            try feignMemory(.warning, in: environment)
            try await Task.sleep(for: .seconds(40))
            #expect(lines().isEmpty, "a spell of 10 seconds tells nothing")

            try feignMemory(.critical, in: environment)
            let critical = Date.now
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    lines().contains { $0.event == "post" }
                }, "posted")
            let post = try #require(lines().first { $0.event == "post" })
            let after = post.date.timeIntervalSince(critical)
            #expect((28...55).contains(after), "posted \(after) s after the pressure turned critical")
            #expect(post.title == "Your Mac is low on memory")
            let size = MachineMemory.spoken(2 << 30)
            #expect(
                post.body == "\(name) runs with \(size). Shut it down or suspend it to give its memory back.",
                "\(post.body ?? "")")
            #expect(post.thread == "memory" && post.sound != true && post.actions?.isEmpty == true)
            #expect(try environment.info(of: name).status.state == .running)
            #expect(try environment.guestOutput(name, "echo", "answers").contains("answers"))

            try feignMemory(.normal, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    lines().contains { $0.event == "withdraw" }
                }, "withdrawn once the Mac is back to normal")
            try await IntegrationEnvironment.quitTheApp()
        }

        // (b) A hot Mac: osmatesd logs it, the machine runs on, and the person's snapshot is taken at once; the
        // schedule's wait is unit tested, as a scheduled snapshot is due only an hour into a run.
        @Test(.timeLimit(.minutes(20))) func aHotMacKeepsItsMachinesAndThePersonsSnapshots() async throws {
            let environment = try #require(environment)
            defer { forget(in: environment) }
            let (name, _) = try machine("it-heat", window: false, in: environment)
            defer { environment.remove(name) }
            let started = Date.now
            for level in [ThermalLevel.fair, .serious, .critical] {
                try feignHeat(level, in: environment)
                #expect(try await logs("thermal state \(level.rawValue)", since: started, in: environment), "\(level)")
            }
            let snapshot = ContinuousClock.now
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "while-hot")
            print("HOST-STRESS the person's snapshot took \(ContinuousClock.now - snapshot) while the Mac was hot")
            let listed = try environment.run(environment.cli, "snapshot", "list", name)
            #expect(listed.contains("while-hot"), "\(listed)")
            #expect(try environment.info(of: name).status.state == .running)
            #expect(try environment.guestOutput(name, "echo", "answers").contains("answers"))
            try feignHeat(.nominal, in: environment)
            #expect(try await logs("thermal state nominal", since: started, in: environment))
        }

        // (c) A screen smaller than the window: the window fits it and the guest keeps its 1280 x 800.
        @Test(.timeLimit(.minutes(20))) func aWindowFitsASmallerScreenAndTheGuestKeepsItsSize() async throws {
            let environment = try #require(environment)
            defer { forget(in: environment) }
            let (name, id) = try machine("it-screen", window: true, in: environment)
            defer { environment.remove(name) }
            let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
            var before: CGRect?
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    before = Self.window(of: worker)
                    return before.map { $0.width > 800 || $0.height > 600 } == true
                }, "its window is larger than 800 x 600 points: \(String(describing: before))")
            #expect(try shownSize(of: name, in: environment).map { $0 == (1280, 800) } == true)

            try feignScreen("800x600", for: id, in: environment)
            var fitted: CGRect?
            #expect(
                try await environment.eventually(timeout: .seconds(10), every: .milliseconds(250)) {
                    fitted = Self.window(of: worker)
                    return fitted.map { $0.width <= 800.5 && $0.height <= 600.5 } == true
                }, "fitted within 10 s: \(String(describing: fitted))")
            try await Task.sleep(for: .seconds(5))
            let kept = try shownSize(of: name, in: environment)
            #expect(kept.map { $0 == (1280, 800) } == true, "the guest keeps its size: \(String(describing: kept))")
            let events = try environment.events(of: name).joined(separator: "\n")
            print("HOST-STRESS the window went from \(String(describing: before)) to \(String(describing: fitted))")

            try feignScreen(nil, for: id, in: environment)
            try await Task.sleep(for: .seconds(3))
            #expect(Self.window(of: worker).map { $0.width <= 800.5 && $0.height <= 600.5 } == true, "it stays fitted")
            #expect(try shownSize(of: name, in: environment).map { $0 == (1280, 800) } == true, "\(events)")
        }

        // (d) Every condition in turn and then together while the guest prints a numbered line every half second:
        // the stream goes on but while the Mac sleeps, nothing says the guest stopped answering, and the machine ends
        // running at its own size. Critical memory lasts 20 seconds, under the notice's wait, so that no notification
        // reaches the person.
        @Test(.timeLimit(.minutes(30))) func runsThroughEveryConditionAtOnce() async throws {
            let environment = try #require(environment)
            defer { forget(in: environment) }
            let (name, id) = try machine("it-stress", window: true, in: environment)
            defer { environment.remove(name) }
            let stream = try GuestStream(machine: name, in: environment)
            defer { stream.stop() }
            try await Task.sleep(for: .seconds(3))

            try feignMemory(.critical, in: environment)
            try await Task.sleep(for: .seconds(20))
            try feignMemory(.warning, in: environment)
            try feignHeat(.critical, in: environment)
            try await Task.sleep(for: .seconds(20))
            try feignScreen("900x640", for: id, in: environment)
            try await Task.sleep(for: .seconds(20))
            try feignSleep("asleep", for: id, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                    let status = try environment.info(of: name).status
                    return status.state == .paused && status.pauseReason == .hostAsleep
                }, "paused while the Mac sleeps")
            let asleep = Date.now
            try await Task.sleep(for: .seconds(20))
            let woke = Date.now
            try feignSleep("awake", for: id, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                    try environment.info(of: name).status.state == .running
                }, "running again after the wake")
            try await Task.sleep(for: .seconds(20))
            try feignMemory(.normal, in: environment)
            try feignHeat(.nominal, in: environment)
            try feignScreen(nil, for: id, in: environment)
            try await Task.sleep(for: .seconds(10))

            let during = stream.lines.filter { $0.arrived > asleep.addingTimeInterval(1) && $0.arrived < woke }
            #expect(during.isEmpty, "\(during.count) lines while the Mac slept")
            let gaps = zip(stream.lines, stream.lines.dropFirst()).map { $1.arrived.timeIntervalSince($0.arrived) }
            #expect(gaps.filter { $0 > 3 }.count <= 1, "one gap, the sleep's: \(gaps.filter { $0 > 3 })")
            #expect(stream.isUnbroken, "the stream is unbroken: \(stream.summary)")
            #expect(try environment.info(of: name).status.state == .running)
            #expect(try shownSize(of: name, in: environment).map { $0 == (1280, 800) } == true)
            let events = try environment.events(of: name)
            #expect(
                !events.contains { $0.contains("stopped answering") || $0.contains("is not responding") },
                "\(events)")
        }
    }
}

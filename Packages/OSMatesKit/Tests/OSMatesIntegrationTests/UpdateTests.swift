import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0093: OSMates updated while machines run. A, the build under test, runs from <work>/update/OSMates.app; the
// variant `make update-variant` builds, B, takes its place by RENAME_SWAP, and A's copy is deleted as Sparkle deletes
// it. One guest at a time; every machine is deleted and OSMATES_APP's osmatesd put back at each test's end. ADR-0094:
// each machine's first start on B saves it first, and a revert to that snapshot brings back its disk from before.
extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(if: UpdateSwap.variant != nil, "Set OSMATES_UPDATE_VARIANT; make update-variant builds it."))
    struct Update {
        let environment = IntegrationEnvironment.current

        // The stop rule: clients and a worker of A go on once A's bundle is deleted, and A's osmatesd answers an agent
        // whose command-line tool's file is gone (ADR-0093 point 11).
        @Test(.timeLimit(.minutes(20)))
        func earlierBuildKeepsTalkingOnceItsBundleIsDeleted() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-talk")
            defer { swap.delete(name) }
            let earlier = swap.current
            try earlier.allowAgents(on: name)
            let exec = Process()
            exec.executableURL = earlier.cli
            exec.arguments = ["vm", "exec", name, "--", "sh", "-c", "sleep 45; echo done"]
            let printed = Pipe()
            exec.standardOutput = printed
            exec.standardError = FileHandle.nullDevice
            try exec.run()
            let session = try MCPLines(cli: earlier.cli)
            defer { session.close() }
            _ = try await session.initialize("2025-06-18")

            try swap.swap()

            let answered = try await session.call("vm_exec", ["vm": name, "argv": ["echo", "after"]], modern: false)
            #expect(MCPLines.text(of: answered).contains("after"), "\(answered)")
            let output = String(decoding: printed.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            exec.waitUntilExit()
            #expect(exec.terminationStatus == 0 && output.contains("done"), "exit \(exec.terminationStatus): \(output)")
            let report = try swap.report()
            #expect(report.service.build.version == swap.earlierVersion, "\(report.service)")
            #expect(report.installed?.version == swap.nextVersion)
            #expect(
                report.plan.items.contains { $0.name == name && $0.kind == "machine" && $0.holds },
                "\(report.plan.items)")
            let screenshot = try await session.call("vm_screenshot", ["vm": name], modern: false)
            #expect(
                (screenshot["result"] as? [String: Any])?["isError"] == nil, "A's worker still answers: \(screenshot)")
        }

        // A Debian machine suspends under A, and B's osmatesd resumes it in a worker of B, whose agent replaces A's.
        @Test(.timeLimit(.minutes(35)))
        func suspendsAndResumesADebianMachineAcrossABuild() async throws {
            let environment = try #require(environment)
            let swap = try UpdateSwap.prepare(environment)
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-debian")
            defer { swap.delete(name) }
            let earlier = swap.current
            let boot = try UpdateSwap.bootID(of: name, in: earlier)
            try UpdateSwap.writeMarker(name, value: "before", in: earlier)
            try earlier.run(earlier.cli, "vm", "exec", name, "--", "sh", "-c", "echo kept > /dev/shm/it-marker")
            try earlier.run(
                earlier.cli, "vm", "exec", name, "--", "systemd-run", "--unit=it-sleep", "/bin/sleep", "3600")
            let sleeper = try earlier.guestOutput(name, "systemctl", "show", "-p", "MainPID", "--value", "it-sleep")
            let worker = try #require(try earlier.info(of: name).status.workerProcessIdentifier)
            let daemon = try swap.report().service.processIdentifier
            let (earlierAgent, nextAgent) = (try environment.appAgent(for: .linux), try swap.next.appAgent(for: .linux))
            let bundle = try swap.bundle(of: name)
            let server = try ByteServer(size: 1 << 20)
            defer { server.stop() }

            let swapped = try swap.swap()
            let refused = try IntegrationEnvironment.finished(swap.current.cli, ["vm", "exec", name, "--", "true"])
            #expect(refused.status == 75 && refused.errors.contains(name), "\(refused.status): \(refused.errors)")
            let marked = Locked(false)
            let watching = Task.detached {
                while !Task.isCancelled {
                    if FileManager.default.fileExists(atPath: bundle.afterUpdate.path),
                        !FileManager.default.fileExists(atPath: bundle.suspension.record.path)
                    {
                        marked.withLock { $0 = true }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            let finished = try swap.finish()
            watching.cancel()

            #expect(finished.worked, "\(finished.errors)")
            #expect(marked.value, "after-update.json was there before the suspend")
            let next = swap.current
            let events = try next.events(of: name).joined(separator: "\n")
            #expect(events.contains("resumed from memory saved"), "\(events)")
            #expect(try UpdateSwap.bootID(of: name, in: next) == boot)
            #expect(try next.guestOutput(name, "cat", "/dev/shm/it-marker") == "kept")
            #expect(try next.guestOutput(name, "systemctl", "show", "-p", "MainPID", "--value", "it-sleep") == sleeper)
            let resumed = try #require(try next.info(of: name).status.workerProcessIdentifier)
            #expect(resumed != worker)
            #expect((IntegrationEnvironment.started(resumed) ?? .distantPast) >= swapped.addingTimeInterval(-1))
            let service = try swap.report().service
            #expect(service.processIdentifier != daemon && service.build.version == swap.nextVersion)
            #expect(service.application == swap.installed.path(percentEncoded: false), "\(service.application)")
            #expect(try next.showsUpdate(of: name, from: earlierAgent, to: nextAgent), "\(events)")
            // The guest's default route can take a moment after the resume.
            var fetched = ""
            #expect(
                try await next.eventually(timeout: .seconds(60)) {
                    fetched =
                        (try? next.guestOutput(
                            name, "sh", "-c",
                            "curl -s -o /dev/null -w '%{size_download}' "
                                + "http://$(ip route | awk '/^default/ { print $3 }'):\(server.port)/")) ?? ""
                    return fetched == "\(1 << 20)"
                }, "the guest reaches the Mac after the resume: \(fetched)")
            #expect(!FileManager.default.fileExists(atPath: bundle.afterUpdate.path), "after-update.json stays")

            let snapshot = try #require(try swap.checkSavedBeforeB(name, swapped: swapped))
            try UpdateSwap.writeMarker(name, value: "after", in: next)
            let reverted = try swap.revert(name, to: snapshot, in: next)
            // The seed may put B's agent in place before the worker's update does.
            #expect(try UpdateSwap.marker(of: name, in: next) == "before")
            #expect(try next.event("guest agent \(nextAgent) connected", of: name, after: reverted) != nil)
            try await next.stopsAndWaits(name)
            try next.run(next.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            #expect(try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.nextVersion, in: next).count == 1)
        }

        // ADR-0094: a machine stopped before the update is saved at its first start on B, and the person goes back:
        // A dragged over B, then a revert to the snapshot before B ran it, which A starts with A's agent.
        @Test(.timeLimit(.minutes(30)))
        func savesAStoppedMachineAndGoesBackToTheEarlierVersion() async throws {
            let environment = try #require(environment)
            let swap = try UpdateSwap.prepare(environment)
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-back")
            defer { swap.delete(name) }
            let earlier = swap.current
            try UpdateSwap.writeMarker(name, value: "before", in: earlier)
            try await earlier.stopsAndWaits(name)
            // ADR-0123: set while it is stopped; the update registers the login job again, and its run in this login
            // session starts nothing.
            try earlier.run(earlier.cli, "vm", "set", name, "--start-at-login")
            defer { _ = try? swap.serving().run(swap.serving().cli, "vm", "set", name, "--no-start-at-login") }
            let (earlierAgent, nextAgent) = (try environment.appAgent(for: .linux), try swap.next.appAgent(for: .linux))

            let swapped = try swap.swap()
            let finished = try swap.finish()
            #expect(finished.worked, "\(finished.errors)")
            let next = swap.current
            // The finish loaded B's job anew, so launchd counts its runs from 0.
            let login = try await environment.loginJobEnded(after: 0)
            #expect(login.parentBundleVersion == swap.nextVersion, "registered from B: \(login)")
            #expect(login.programIdentifier?.hasPrefix("Contents/Helpers/osmatesd") == true, "\(login)")
            #expect(login.lastExit == "0", "\(login)")
            #expect(
                try await environment.eventually(timeout: .seconds(15)) {
                    try environment.loginLog(since: swapped).contains("already ran in this login session")
                })
            try await Task.sleep(for: .seconds(20))
            #expect(try next.info(of: name).status.state == .stopped, "an update starts no machine")
            #expect(try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.nextVersion, in: next).isEmpty)
            let starting = ContinuousClock.now
            try next.run(next.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            print("\(name)'s first start on B took \(ContinuousClock.now - starting).")

            let snapshot = try #require(try swap.checkSavedBeforeB(name, swapped: swapped))
            #expect(try next.events(of: name).contains { $0.contains("guest agent \(nextAgent) connected") })
            try UpdateSwap.writeMarker(name, value: "after", in: next)
            try await next.stopsAndWaits(name)

            try swap.stageEarlier()
            try swap.swap()
            let going = ContinuousClock.now
            let back = try swap.finish()
            print("Going back to A finished in \(ContinuousClock.now - going).")
            #expect(back.worked, "\(back.errors)")
            let restored = swap.current
            #expect(try swap.report().service.build.version == swap.earlierVersion)
            try restored.run(restored.cli, "snapshot", "revert", name, "Before OSMates \(swap.nextVersion)")
            let reverted = try restored.info(of: name)
            #expect(reverted.status.state == .stopped)
            #expect(reverted.configuration?.lastBuild?.version == swap.earlierVersion)
            let after = try restored.lastEvent(of: name)
            try restored.run(restored.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            #expect(try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.earlierVersion, in: restored).isEmpty)
            #expect(
                try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.nextVersion, in: restored).map(\.id) == [
                    snapshot.id
                ])
            #expect(try UpdateSwap.marker(of: name, in: restored) == "before")
            #expect(try restored.event("guest agent \(earlierAgent) connected", of: name, after: after) != nil)
        }

        // A job holds the update until the person cancels it; the machine it ran on suspends after.
        @Test(.timeLimit(.minutes(20)))
        func aJobHoldsTheUpdateUntilItIsCancelled() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-job")
            defer { swap.delete(name) }
            let earlier = swap.current
            struct Job: Decodable { var id: String }
            let job = try JSONDecoder().decode(
                Job.self,
                from: Data(
                    earlier.run(earlier.cli, "vm", "exec", name, "--detach", "--json", "--", "sleep", "300").utf8))

            try swap.swap()

            let status = try swap.current.run(swap.current.cli, "status")
            #expect(status.contains(job.id) && status.contains("[wait, cancel]"), "\(status)")
            let finished = try swap.finish([job.id: "cancel"])
            #expect(finished.worked, "\(finished.errors)")
            #expect(finished.output.contains("cancelling") || finished.output.contains("ended"), "\(finished.output)")
            #expect(try swap.current.info(of: name).status.state == .running)
            // The new osmatesd does not know the earlier one's jobs; the guest shows the cancel.
            let left = try swap.current.guestOutput(name, "sh", "-c", "pgrep -fx 'sleep 300' || true")
            #expect(left.isEmpty, "the cancelled job's process runs on: \(left)")
        }

        // Nothing runs: the next request restarts osmatesd, and launchd starts B's.
        @Test(.timeLimit(.minutes(5)))
        func anIdleOutdatedDaemonRestartsOnTheNextRequest() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let daemon = try swap.report().service.processIdentifier

            try swap.swap()
            let service = try swap.report().service

            #expect(service.processIdentifier != daemon, "the earlier osmatesd answered")
            #expect(service.build.version == swap.nextVersion && service.phase == "serving", "\(service)")
        }

        // Memory the update saved that B cannot load is discarded, and the machine boots from its disk (ADR-0093
        // point 10).
        @Test(.timeLimit(.minutes(25)))
        func aMemoryThatDoesNotLoadBootsFromItsDisk() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-memory")
            defer { swap.delete(name) }
            let boot = try UpdateSwap.bootID(of: name, in: swap.current)
            let bundle = try swap.bundle(of: name)

            try swap.swap()
            let finishing = try swap.startFinishing()
            let suspended = try await swap.environment.eventually(timeout: .seconds(300), every: .milliseconds(100)) {
                FileManager.default.fileExists(atPath: bundle.afterUpdate.path)
                    && FileManager.default.fileExists(atPath: bundle.suspension.record.path)
            }
            kill(finishing.processIdentifier, SIGSTOP)
            kill(finishing.processIdentifier, SIGKILL)
            finishing.waitUntilExit()
            try #require(suspended, "the machine was not suspended with its mark")
            try #require(
                try swap.earlierReport().service.build.version == swap.earlierVersion,
                "the finish went on before the test stopped it")
            let state = bundle.suspension.savedState.virtualizationState
            let handle = try FileHandle(forWritingTo: state)
            try handle.truncate(atOffset: 4096)
            try handle.close()

            let finished = try swap.finish()

            #expect(finished.worked, "\(finished.errors)")
            let next = swap.current
            #expect(
                try await next.eventually(timeout: .seconds(180)) {
                    try next.info(of: name).status.state == .running
                }, "\(name) came back")
            #expect(try UpdateSwap.bootID(of: name, in: next) != boot)
            let detail = try next.info(of: name).status.detail ?? ""
            #expect(detail.contains("does not load") && detail.contains("from its disk"), "\(detail)")
            #expect(try next.events(of: name).contains { $0.contains("its saved memory was discarded") })
        }

        // After a restart of the earlier osmatesd, B's runs, and A's worker keeps its machine, which B lists, protects
        // and ends through `end` (ADR-0093 point 14).
        @Test(.timeLimit(.minutes(20)))
        func aWorkerOfAnotherBuildIsSeenAndSuspended() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-foreign")
            defer { swap.delete(name) }
            let boot = try UpdateSwap.bootID(of: name, in: swap.current)
            let worker = try #require(try swap.current.info(of: name).status.workerProcessIdentifier)

            try swap.swap()
            try swap.environment.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
            let next = swap.current
            var listed: VirtualMachineStatus?
            #expect(
                try await next.eventually(timeout: .seconds(60)) {
                    listed = try next.virtualMachines().first { $0.name == name }
                    return listed?.workerBuild?.contains(swap.earlierVersion) == true
                }, "\(String(describing: listed))")
            #expect(listed?.state == .running && listed?.workerProcessIdentifier == worker)
            let daemon = try swap.report().service.processIdentifier
            let start = next.failure(["vm", "start", name]) ?? ""
            #expect(start.contains("runs in a worker of OSMates \(swap.earlierVersion)"), "\(start)")
            let exec = next.failure(["vm", "exec", name, "--", "true"]) ?? ""
            #expect(exec.contains("Suspend it or quit its window"), "\(exec)")

            let finished = try swap.finish()

            #expect(finished.worked, "\(finished.errors)")
            #expect(try swap.report().service.processIdentifier == daemon, "nothing was registered")
            let resumed = try next.info(of: name).status
            #expect(
                resumed.state == .running && resumed.workerProcessIdentifier != worker && resumed.workerBuild == nil)
            #expect(try UpdateSwap.bootID(of: name, in: next) == boot)
        }

        // `osmates mcp` of A, in both eras, hands its session to B's tool through execv (ADR-0093 point 15).
        @Test(.timeLimit(.minutes(25)))
        func anMCPSessionGoesOnAcrossTheUpdate() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let name = try swap.makeDebian("it-upd-mcp")
            defer { swap.delete(name) }
            let earlier = swap.current
            try earlier.allowAgents(on: name)
            let legacy = try MCPLines(cli: earlier.cli)
            defer { legacy.close() }
            let modern = try MCPLines(cli: earlier.cli)
            defer { modern.close() }
            _ = try await legacy.initialize("2025-11-25")
            _ = try await legacy.request("resources/subscribe", ["uri": "osmates://\(name)/info"], modern: false)
            let before = try await legacy.call("vm_exec", ["vm": name, "argv": ["true"]], modern: false)
            #expect(MCPLines.text(of: before).contains("status 0"), "\(before)")
            let modernBefore = try await modern.call("vm_list", [:], modern: true)
            #expect(MCPLines.serverVersion(of: modernBefore) == swap.earlierVersion)
            let pids = (legacy.processIdentifier, modern.processIdentifier)

            try swap.swap()
            let finished = try swap.finish()
            #expect(finished.worked, "\(finished.errors)")

            let legacyAfter = try await legacy.call("vm_exec", ["vm": name, "argv": ["true"]], modern: false)
            // The session that drives a machine holds its lease (ADR-0077).
            _ = try await legacy.call("control_release", ["vm": name], modern: false)
            let modernAfter = try await modern.call("vm_exec", ["vm": name, "argv": ["true"]], modern: true)
            #expect(MCPLines.text(of: legacyAfter).contains("status 0"), "\(legacyAfter)")
            #expect(MCPLines.text(of: modernAfter).contains("status 0"), "\(modernAfter)")
            #expect(legacy.isRunning && modern.isRunning)
            #expect((legacy.processIdentifier, modern.processIdentifier) == pids)
            #expect(MCPLines.serverVersion(of: modernAfter) == swap.nextVersion, "\(modernAfter)")
            let notified = legacy.notifications("notifications/resources/updated").count
            try swap.current.run(swap.current.cli, "snapshot", "create", name, "--name", "it-after-update")
            #expect(
                try await swap.environment.eventually(timeout: .seconds(60)) {
                    legacy.notifications("notifications/resources/updated").count > notified
                }, "the legacy session's subscription notifies after the update")
        }

        // A copy elsewhere finishes nothing and leaves the daemon of the copy at the install path alone.
        @Test(.timeLimit(.minutes(5)))
        func aCopyElsewhereLeavesTheDaemonAlone() async throws {
            let environment = try #require(environment)
            let swap = try UpdateSwap.prepare(environment)
            defer { swap.restore() }
            let elsewhere = swap.folder.appending(path: "elsewhere/OSMates.app")
            try FileManager.default.createDirectory(
                at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
            try environment.run(URL(filePath: "/usr/bin/ditto"), swap.staged.path, elsewhere.path)
            let daemon = try swap.report().service.processIdentifier

            let finished = try swap.finish(from: elsewhere)

            #expect(finished.status == 1, "\(finished.output)")
            #expect(finished.errors.contains(swap.installed.path(percentEncoded: false)), "\(finished.errors)")
            #expect(try swap.report().service.processIdentifier == daemon)
        }

        // B's osmates from another path than A's osmatesd, before any swap: no guest (ADR-0127 point 6).
        @Test(.timeLimit(.minutes(5)))
        func anotherCopysCommandNamesBothCopies() async throws {
            let swap = try UpdateSwap.prepare(try #require(environment))
            defer { swap.restore() }
            let other = IntegrationEnvironment(app: swap.staged, guest: swap.environment.guest)
            let installed = swap.installed.path(percentEncoded: false)
            let copies =
                "This osmates is OSMates \(swap.nextVersion) at \(swap.staged.path(percentEncoded: false)), and "
                + "OSMates \(swap.earlierVersion) at \(installed) runs the service."
            let command = "'\(installed)/Contents/Helpers/osmates'"

            let list = try IntegrationEnvironment.finished(other.cli, ["vm", "list"])
            #expect(list.status == 1, "\(list.status): \(list.errors)")
            #expect(
                list.errors.split(separator: "\n").map(String.init) == [
                    "osmates: " + copies, "Use the osmates of the copy that runs the service.",
                    "To run this command with it: \(command) vm list",
                ], "\(list.errors)")

            let exec = try IntegrationEnvironment.finished(other.cli, ["vm", "exec", "it-none", "--", "true"])
            #expect(exec.status == 125, "\(exec.status): \(exec.errors)")
            #expect(
                exec.errors.contains("To run this command with it: \(command) vm exec it-none -- true"),
                "\(exec.errors)")

            let session = try MCPLines(cli: other.cli)
            defer { session.close() }
            _ = try await session.initialize("2025-06-18")
            let answered = MCPLines.text(of: try await session.call("vm_list", [:], modern: false))
            #expect(answered.hasPrefix(copies), "\(answered)")
            #expect(answered.contains("To register this agent with it: \(command) mcp install <client>"), "\(answered)")
            #expect(try swap.report().service.build.version == swap.earlierVersion, "A's osmatesd still serves")
        }

        // A throwaway clone of a Windows base suspends under A with Notepad's text and a PowerShell process, and
        // resumes under B with both, its clock set and its agent replaced. Its processor stays as A saw it after B's
        // cold start, also when B is built with another `ProcessorModel.standard`, as CONTRIBUTING.md says (ADR-0096).
        @Test(
            .enabled(if: IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE") != nil, "Set OSMATES_WINDOWS_BASE."),
            .timeLimit(.minutes(60)))
        func suspendsAWindowsCloneAcrossABuild() async throws {
            let environment = try #require(environment)
            let base = try #require(IntegrationEnvironment.setting("OSMATES_WINDOWS_BASE"))
            let swap = try UpdateSwap.prepare(environment)
            defer { swap.restore() }
            let earlier = swap.current
            let name = "it-upd-windows-\(UUID().uuidString.prefix(6).lowercased())"
            try earlier.run(earlier.cli, "vm", "clone", base, name, "--clipboard", "off")
            defer { swap.delete(name) }
            let cloned = try earlier.lastEvent(of: name)
            let set = WindowsDriverSet.current
            let recorded = try earlier.info(of: name).configuration?.windowsDrivers
            try earlier.run(earlier.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            // A base made before A's driver set gets it at this start, after a snapshot and before the agent serves.
            let startEvents = try earlier.events(of: name, after: cloned)
            let installed = startEvents.firstIndex { $0.contains("Windows drivers \(set.name): ") }
            if recorded?.set != set.id {
                let connected = startEvents.firstIndex { $0.contains("guest agent") && $0.contains(" connected") }
                #expect(installed != nil && connected != nil, "\(startEvents)")
                if let installed, let connected {
                    #expect(installed < connected, "\(startEvents)")
                }
                let record = try #require(try earlier.info(of: name).configuration?.windowsDrivers)
                #expect(record.set == set.id && record.snapshot != nil, "\(record)")
                let snapshots = try earlier.run(earlier.cli, "snapshot", "list", name)
                #expect(record.snapshotName.map(snapshots.contains) == true, "\(snapshots)")
            } else {
                #expect(installed == nil, "\(startEvents)")
            }
            // `--wait agent` answers once the base's clone has the app's driver set, whose pass that first start's
            // restart can cut and the next hand-out finishes (ADR-0114); then the account signs in by itself
            // (ADR-0055 point 1).
            try #require(
                try await earlier.eventually(timeout: .seconds(600), every: .seconds(2)) {
                    let events = try earlier.events(of: name, after: cloned)
                    guard let restarted = events.lastIndex(where: { $0.contains("the guest restarted") }) else {
                        return false
                    }
                    return events[restarted...].contains { $0.contains(" is signed in") }
                        && (try? earlier.guestOutput(name, options: ["--desktop"], "whoami.exe")) != nil
                }, "the clone's first start restarts Windows, signs in and runs a desktop program")
            let windows = IntegrationTests.Windows()
            func power(_ script: String, in copy: IntegrationEnvironment) throws -> String {
                try copy.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", script)
            }
            let processor = try #require(try earlier.info(of: name).configuration?.processor)
            let underA = try windows.hardware(of: name, in: earlier)
            _ = try earlier.exec(
                name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
                options: ["--desktop"])
            _ = try await windows.turnsNotepadsSpellCheckOff(name, in: earlier)
            let text = SeededText.printable(count: 100, seed: 9300)
            let document = try await windows.notepadsDocument(name, in: earlier)
            _ = try earlier.act(name, document.ref, "focus")
            try earlier.run(earlier.cli, "vm", "type", name, "--method", "keys", text)
            #expect(try await windows.settledText(of: document, in: name, environment: earlier) == text)
            try UpdateSwap.writeMarker(name, value: "before", system: .windows, in: earlier)
            let sleeper = try power(
                "(Start-Process -PassThru -WindowStyle Hidden powershell.exe -ArgumentList '-NoProfile','-Command',"
                    + "'Start-Sleep 3600').Id", in: earlier)
            // Uptime, as SuspendTests checks a resume: LastBootUpTime moves when the clock is set after the resume.
            let uptime = try #require(Int64(try power("[Environment]::TickCount", in: earlier)))
            let suspending = ContinuousClock.now
            let (earlierAgent, nextAgent) = (
                try environment.appAgent(for: .windows), try swap.next.appAgent(for: .windows)
            )
            let report = try swap.report()
            #expect(report.plan.items.contains { $0.name == name })

            let beforeSwap = try earlier.lastEvent(of: name)
            let swapped = try swap.swap()
            let started = ContinuousClock.now
            let finished = try swap.finish()
            print("The Windows clone's update took \(ContinuousClock.now - started).")
            print("The Windows clone's events:\n" + (try swap.current.events(of: name)).joined(separator: "\n"))

            #expect(finished.worked && finished.output.contains("\(name): suspended"), "\(finished.output)")
            let next = swap.current
            let later = try #require(Int64(try power("[Environment]::TickCount", in: next)))
            let since = Int64((ContinuousClock.now - suspending) / .milliseconds(1))
            #expect(later >= uptime && later - uptime < since + 30_000, "uptime \(uptime) ms, then \(later) ms")
            #expect(try power("(Get-Process -Id \(sleeper)).Id", in: next) == sleeper)
            let kept = try await windows.settledText(
                of: try await windows.notepadsDocument(name, in: next), in: name, environment: next)
            #expect(kept == text, "Notepad after the update: \(IntegrationTests.Windows.firstDifference(kept, text))")
            #expect(
                try await next.eventually(timeout: .seconds(60)) {
                    let utc = try power("[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()", in: next)
                    return abs((Int64(utc) ?? 0) - Int64(Date.now.timeIntervalSince1970 * 1000)) < 2000
                }, "the guest's clock set after the resume")
            #expect(try next.showsUpdate(of: name, from: earlierAgent, to: nextAgent))
            _ = try? next.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])

            // The disk the suspend left holds A's agent, which B's worker replaces again.
            let snapshot = try #require(try swap.checkSavedBeforeB(name, swapped: swapped))
            try UpdateSwap.writeMarker(name, value: "after", system: .windows, in: next)
            let reverted = try swap.revert(name, to: snapshot, in: next)
            #expect(
                try await next.eventually(timeout: .seconds(600)) {
                    try next.showsUpdate(of: name, from: earlierAgent, to: nextAgent, after: reverted)
                }, "\((try? next.events(of: name, after: reverted)) ?? [])")
            #expect(try UpdateSwap.marker(of: name, system: .windows, in: next) == "before")
            let bootEvents = (try? power(Self.bootEvents, in: next)) ?? "-"
            print("The Windows clone's boot events after the revert:\n" + bootEvents)
            try await next.stopsAndWaits(name)
            try next.run(next.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(900))
            #expect(try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.nextVersion, in: next).count == 1)
            // B has the set A left: the resume, the revert and the cold start pass nothing (ADR-0114).
            let underBEvents = try next.events(of: name, after: beforeSwap)
            print("The Windows clone's events under B:\n" + underBEvents.joined(separator: "\n"))
            #expect(!underBEvents.contains { $0.contains("Windows drivers \(set.name): ") }, "\(underBEvents)")
            #expect(try next.info(of: name).configuration?.processor == processor)
            var underB: IntegrationTests.Windows.Hardware?
            _ = try await next.eventually(timeout: .seconds(120)) {
                underB = try? windows.hardware(of: name, in: next)
                return underB != nil
            }
            let after = try #require(underB)
            #expect(
                [after.processor, after.processorManufacturer, after.processorID]
                    == [underA.processor, underA.processorManufacturer, underA.processorID], "\(after)")
            #expect(
                after.maxClockSpeeds == underA.maxClockSpeeds, "A \(underA.maxClockSpeeds), B \(after.maxClockSpeeds)")
            #expect(after.processorNameStrings == underA.processorNameStrings && after.midrs == underA.midrs)
        }

        // How Windows took the boot from a disk its suspend left, as after a power cut, newest first: Kernel-Power 41,
        // NTFS and bugchecks from the System log, and chkdsk's and autochk's results, which Windows writes to the
        // Application log as Chkdsk and Wininit. WER's own 1001 events there are not bugchecks.
        static let bootEvents = #"""
            & {
                Get-WinEvent -LogName System -MaxEvents 500 -ErrorAction SilentlyContinue |
                    Where-Object { ($_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41) -or
                        $_.ProviderName -match 'Ntfs' -or $_.Id -eq 1001 }
                Get-WinEvent -LogName Application -MaxEvents 500 -ErrorAction SilentlyContinue |
                    Where-Object { $_.ProviderName -in 'Chkdsk', 'Wininit' }
            } |
                Sort-Object TimeCreated -Descending |
                Select-Object -First 10 |
                ForEach-Object { '{0:o} {1} {2} {3}: {4}' -f $_.TimeCreated, $_.LogName, $_.ProviderName, $_.Id, ($_.Message -replace '\s+', ' ') }
            """#

        // A clone of a macOS machine: a cold boot after a run whose agent answered has no tools share, so the plan
        // offers Suspend; the update keeps its boot session, and B's worker runs it with B's agent.
        @Test(
            .enabled(
                if: IntegrationEnvironment.setting("OSMATES_UPDATE_MACOS_SOURCE") != nil,
                "Set OSMATES_UPDATE_MACOS_SOURCE to a stopped macOS library machine."),
            .timeLimit(.minutes(60)))
        func suspendsAMacOSMachineAcrossABuild() async throws {
            let environment = try #require(environment)
            let source = try #require(IntegrationEnvironment.setting("OSMATES_UPDATE_MACOS_SOURCE"))
            let swap = try UpdateSwap.prepare(environment)
            defer { swap.restore() }
            let earlier = swap.current
            let name = "it-upd-macos-\(UUID().uuidString.prefix(6).lowercased())"
            try earlier.run(earlier.cli, "vm", "clone", source, name)
            defer { swap.delete(name) }
            try earlier.run(earlier.cli, "vm", "start", name, "--no-window", "--wait", "agent", timeout: .seconds(900))
            try await earlier.stopsAndWaits(name)
            try earlier.run(earlier.cli, "vm", "start", name, "--no-window", "--wait", "agent", timeout: .seconds(900))
            let share = try earlier.exec(name, ["test", "-d", "/Volumes/My Shared Files"])
            #expect(share.exitCode == 1, "a cold boot after a run whose agent answered has no tools share")
            let session = try earlier.guestOutput(name, "sysctl", "-n", "kern.bootsessionuuid")
            let (earlierAgent, nextAgent) = (try environment.appAgent(for: .macOS), try swap.next.appAgent(for: .macOS))
            try UpdateSwap.writeMarker(name, value: "before", system: .macOS, in: earlier)

            let swapped = try swap.swap()
            let status = try swap.current.run(swap.current.cli, "status")
            let item = try #require(try swap.report().plan.items.first { $0.name == name })
            let line = status.split(separator: "\n").first { $0.contains(item.id) }.map(String.init) ?? status
            let offersSuspend = line.contains("[suspend")
            let refusal = item.refusal.map { " It cannot be suspended: \($0)." } ?? ""
            print("The plan for \(name): \(status)\(refusal)")
            #expect(offersSuspend, "Suspend is not offered: \(line)\(refusal)")
            // Shutting down after a refusal still lets the agent update below be checked.
            let finished = try swap.finish([item.id: offersSuspend ? "suspend" : "shutDown"])

            #expect(finished.worked, "\(finished.errors)")
            let next = swap.current
            #expect(
                try await next.eventually(timeout: .seconds(600)) {
                    try next.info(of: name).status.state == .running
                })
            if offersSuspend {
                #expect(try next.guestOutput(name, "sysctl", "-n", "kern.bootsessionuuid") == session)
            }
            #expect(
                try await next.eventually(timeout: .seconds(300)) {
                    try next.showsUpdate(of: name, from: earlierAgent, to: nextAgent)
                }, "\((try? next.events(of: name)) ?? [])")

            // The source may come from another build, so only the snapshot before B counts.
            let snapshot = try #require(try swap.checkSavedBeforeB(name, swapped: swapped))
            try UpdateSwap.writeMarker(name, value: "after", system: .macOS, in: next)
            let reverted = try swap.revert(name, to: snapshot, in: next)
            #expect(
                try await next.eventually(timeout: .seconds(600)) {
                    try next.showsUpdate(of: name, from: earlierAgent, to: nextAgent, after: reverted)
                }, "\((try? next.events(of: name, after: reverted)) ?? [])")
            #expect(try UpdateSwap.marker(of: name, system: .macOS, in: next) == "before")
            try await next.stopsAndWaits(name)
            try next.run(next.cli, "vm", "start", name, "--no-window", "--wait", "agent", timeout: .seconds(900))
            #expect(try UpdateSwap.beforeUpdateSnapshots(of: name, to: swap.nextVersion, in: next).count == 1)
        }
    }
}

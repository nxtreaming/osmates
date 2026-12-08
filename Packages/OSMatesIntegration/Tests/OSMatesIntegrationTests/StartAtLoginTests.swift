import CoreGraphics
import Foundation
import OSMatesDomain
import Testing

// osmatesd ended and launchd running the login job as at a new login start the machines set to start at login,
// without a window, a suspended one resumed; the same session, a start on demand and the setting off start nothing
// (ADR-0123). Removing the session record stands in for the new session a login brings, since this Mac cannot log out.
// One guest at a time; every machine the suite makes is deleted, and its setting cleared, at the end.
extension IntegrationTests {
    @Suite(.serialized) struct StartAtLogin {
        let environment = IntegrationEnvironment.current

        static let line = "Starts without a window when the person logs in to the Mac, and resumes if it was suspended."

        // The windows a worker shows on the Mac's screen.
        static func windows(of worker: Int32) -> Int {
            let listed = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            return listed.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == worker }.count
        }

        func runs(_ name: String, in environment: IntegrationEnvironment) async throws -> Bool {
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.info(of: name).status.state == .running
            }
        }

        // The unified log may show a line a moment after it was written.
        func logs(_ text: String, since date: Date, in environment: IntegrationEnvironment) async throws -> Bool {
            try await environment.eventually(timeout: .seconds(15)) {
                try environment.loginLog(since: date).contains(text)
            }
        }

        func answers(_ name: String, _ arguments: [String], in environment: IntegrationEnvironment) async throws
            -> String?
        {
            var answer: String?
            _ = try await environment.eventually(timeout: .seconds(90), every: .seconds(2)) {
                answer = try? environment.guestOutput(name, arguments)
                return answer != nil
            }
            return answer
        }

        // After endDaemon: the login's osmatesd numbers its events from 1 again, so all of them follow the login.
        func resumedAtLogin(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            try environment.event("resumed from memory", of: name, after: 0) != nil
        }

        // ADR-0123 points 3 to 8, on two library Debian 13 machines of 2 GiB: one set, one not.
        @Test(.timeLimit(.minutes(20)))
        func startsALinuxMachineAtLogin() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(6).lowercased()
            let (on, off) = ("login-on-\(unique)", "login-off-\(unique)")
            defer {
                _ = try? environment.run(environment.cli, "vm", "set", on, "--no-start-at-login")
                environment.remove(on)
                environment.remove(off)
            }
            for name in [on, off] {
                try environment.run(
                    environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G",
                    "--user", "osmates")
            }
            let registered = try #require(environment.loginJob, "the login job is registered")
            #expect(registered.programIdentifier?.hasPrefix("Contents/Helpers/osmatesd") == true, "\(registered)")
            #expect(registered.parentBundle == "com.osmates.OSMates", "\(registered)")

            // vm set, vm info and its JSON say it; the other machine says nothing.
            let set = try environment.run(environment.cli, "vm", "set", on, "--start-at-login")
            #expect(set.contains(Self.line), "\(set)")
            #expect(try environment.run(environment.cli, "vm", "info", on).contains(Self.line))
            #expect(try environment.info(of: on).configuration?.startsAtLogin == true)
            #expect(try !environment.run(environment.cli, "vm", "info", off).contains(Self.line))
            #expect(try environment.info(of: off).configuration?.startsAtLogin == nil)
            #expect(throws: CommandFailure.self, "the harness registers nothing while a machine starts at login") {
                try environment.registerDaemon()
            }

            // Suspended, then a login: it resumes in the same boot, without a window; the other stays stopped.
            try environment.run(environment.cli, "vm", "start", on, "--no-window", "--wait", "agent")
            let bootID = try environment.guestOutput(on, "cat", "/proc/sys/kernel/random/boot_id")
            try environment.run(environment.cli, "vm", "suspend", on)
            #expect(try environment.info(of: on).status.state == .suspended)
            try await environment.endDaemon()
            let loggedIn = Date.now
            let ran = try await environment.runLoginJob(asANewLogin: true)
            let asked = ContinuousClock.now
            #expect(ran.lastExit == "0", "\(ran)")
            #expect(try await runs(on, in: environment), "\(on) runs within 60 s of the login")
            #expect(try await answers(on, ["cat", "/proc/sys/kernel/random/boot_id"], in: environment) == bootID)
            print("\(on) answered vm exec \(ContinuousClock.now - asked) after the login job.")
            #expect(try resumedAtLogin(on, in: environment))
            let worker = try #require(try environment.info(of: on).status.workerProcessIdentifier)
            #expect(Self.windows(of: worker) == 0, "it started without a window")
            #expect(try environment.info(of: off).status.state == .stopped)
            #expect(try await logs("Asked osmatesd to start \(on) at login", since: loggedIn, in: environment))
            let program = environment.app.appending(path: "Contents/Helpers/osmatesd").resolvingSymlinksInPath()
            #expect(
                try await logs("(\(program.path(percentEncoded: false)))", since: loggedIn, in: environment),
                "launchd ran the build's osmatesd")

            // The same session, as a registration or an update: the job starts no osmatesd and nothing starts.
            try await environment.stopsAndWaits(on)
            try await environment.endDaemon()
            let again = Date.now
            #expect(try await environment.runLoginJob(asANewLogin: false).lastExit == "0")
            try await Task.sleep(for: .seconds(10))
            #expect(environment.daemonPid == nil, "the job started no osmatesd")
            #expect(try await logs("already ran in this login session", since: again, in: environment))
            #expect(try environment.info(of: on).status.state == .stopped)

            // osmatesd started on demand after a crash runs no login job.
            try environment.run(
                URL(filePath: "/bin/launchctl"), "kill", "SIGKILL",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
            _ = try await environment.eventually(timeout: .seconds(10)) { environment.daemonPid == nil }
            try environment.run(environment.cli, "status")
            try await Task.sleep(for: .seconds(20))
            #expect(try environment.info(of: on).status.state == .stopped, "a start on demand starts nothing")

            // A cold boot at the next login.
            try await environment.endDaemon()
            #expect(try await environment.runLoginJob(asANewLogin: true).lastExit == "0")
            #expect(try await runs(on, in: environment))
            let booted = try await answers(on, ["cat", "/proc/sys/kernel/random/boot_id"], in: environment)
            #expect(booted != nil && booted != bootID, "a stopped machine boots: \(booted ?? "no answer")")

            // Off: the job starts no osmatesd.
            try await environment.stopsAndWaits(on)
            try environment.run(environment.cli, "vm", "set", on, "--no-start-at-login")
            try await environment.endDaemon()
            let unset = Date.now
            #expect(try await environment.runLoginJob(asANewLogin: true).lastExit == "0")
            try await Task.sleep(for: .seconds(10))
            #expect(environment.daemonPid == nil, "with nothing set the job starts no osmatesd")
            #expect(try await logs("No machine starts at login", since: unset, in: environment))
            #expect(try environment.info(of: on).status.state == .stopped)
        }

        // The engine's resume at a login: a volatile registry key, which Windows drops at a restart, is still there.
        @Test(
            .timeLimit(.minutes(30)),
            .enabled(
                if: WindowsRun.Settings.current.base != nil || WindowsRun.Settings.current.machine != nil,
                "Set OSMATES_WINDOWS_MACHINE, OSMATES_WINDOWS_BASE and OSMATES_WINDOWS_ISO."))
        func resumesAWindowsCloneAtLogin() async throws {
            let environment = try #require(environment)
            let run = try await WindowsRun.prepare(in: environment)
            let name = run.name
            defer {
                _ = try? environment.run(environment.cli, "vm", "set", name, "--no-start-at-login")
                if run.madeHere {
                    environment.remove(name)
                } else {
                    _ = try? environment.run(environment.cli, "vm", "stop", name, "--discard")
                }
            }
            let key = "HKLM:\\SOFTWARE\\OSMatesStartAtLogin"
            let powerShell = ["powershell.exe", "-NoProfile", "-Command"]
            try environment.run(environment.cli, "vm", "set", name, "--start-at-login")
            if try environment.info(of: name).status.state.isFinal {
                try await run.startsAlone(name, "--no-window", "--wait", "agent")
            }
            _ = try environment.guestOutput(
                name,
                powerShell + [
                    "[Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SOFTWARE\\OSMatesStartAtLogin', $true, "
                        + "[Microsoft.Win32.RegistryOptions]::Volatile).Close()"
                ])
            #expect(try environment.guestOutput(name, powerShell + ["Test-Path \(key)"]) == "True")
            try environment.run(environment.cli, "vm", "suspend", name)

            try await environment.endDaemon()
            #expect(try await environment.runLoginJob(asANewLogin: true).lastExit == "0")
            let asked = ContinuousClock.now
            #expect(try await runs(name, in: environment), "\(name) runs within 60 s of the login")
            let version = try await answers(name, ["cmd.exe", "/c", "ver"], in: environment)
            print("\(name) answered vm exec \(ContinuousClock.now - asked) after the login job.")
            #expect(version?.contains("Windows") == true, "\(version ?? "no answer")")
            #expect(
                try environment.guestOutput(name, powerShell + ["Test-Path \(key)"]) == "True",
                "resumed, not booted: the volatile key is still there")
            #expect(try resumedAtLogin(name, in: environment))
            let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
            #expect(Self.windows(of: worker) == 0, "it started without a window")

            try environment.run(environment.cli, "vm", "set", name, "--no-start-at-login")
            try environment.run(environment.cli, "vm", "stop", name)
            try await run.waitUntilStopped()
        }

        // Virtualization.framework's resume of a macOS clone at a login: loginwindow keeps its process and start.
        @Test(
            .timeLimit(.minutes(30)),
            .enabled(if: MacOSBase.Settings.current.base != nil, "Set OSMATES_MACOS_BASE and OSMATES_MACOS_IPSW."))
        func resumesAMacOSCloneAtLogin() async throws {
            let environment = try #require(environment)
            let settings = MacOSBase.Settings.current
            let ipsw = try #require(settings.ipsw, "OSMATES_MACOS_BASE needs OSMATES_MACOS_IPSW")
            let baseRun = try await MacOSBase.run(ipsw, in: environment)
            let (base, _) = try MacOSBase.resolve(try #require(settings.base), for: baseRun, in: environment)
            let name = "login-mac-\(UUID().uuidString.prefix(6).lowercased())"
            defer {
                _ = try? environment.run(environment.cli, "vm", "set", name, "--no-start-at-login")
                environment.remove(name)
            }
            _ = try MacOSBase.clone(base.name, as: name, in: environment)
            try environment.run(environment.cli, "vm", "set", name, "--start-at-login")
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let loginWindow = [
                "/bin/sh", "-c", "pid=$(pgrep -x loginwindow | head -1); echo \"$pid $(ps -o lstart= -p $pid)\"",
            ]
            let before = try environment.guestOutput(name, loginWindow)
            let suspended = try IntegrationEnvironment.finished(environment.cli, ["vm", "suspend", name])
            guard suspended.worked else {
                let said: Comment = "\(name) did not suspend: \(suspended.errors)"
                if IntegrationTests.Unattended.refusals.contains(where: suspended.errors.contains) {
                    withKnownIssue("Virtualization.framework does not save every machine") { Issue.record(said) }
                } else {
                    Issue.record(said)
                }
                return
            }

            try await environment.endDaemon()
            #expect(try await environment.runLoginJob(asANewLogin: true).lastExit == "0")
            #expect(try await runs(name, in: environment), "\(name) runs within 60 s of the login")
            let after = try await answers(name, loginWindow, in: environment)
            #expect(after == before, "resumed, not booted: loginwindow \(before), then \(after ?? "no answer")")
            #expect(try resumedAtLogin(name, in: environment))
            let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
            #expect(Self.windows(of: worker) == 0, "it started without a window")
            try environment.run(environment.cli, "vm", "set", name, "--no-start-at-login")
        }
    }
}

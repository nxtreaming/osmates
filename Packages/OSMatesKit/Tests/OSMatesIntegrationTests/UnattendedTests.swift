import AppKit
import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import Testing

// An unattended run on Linux, macOS and Windows machines, one at a time, with their windows closed, then with
// the Mac's displays asleep, then with its screen locked and the displays on. Each call works, or answers within 30 s
// with a reason (ADR-0071). It sleeps the displays after 10 minutes without input and may wake them to the lock
// screen, so it runs only with OSMATES_UNATTENDED=1, and its locked phase only with OSMATES_UNATTENDED_LOCKED=1 on a
// Mac that asks for its password once the display sleeps (sysadminctl -screenLock). The macOS machine is
// OSMATES_MACOS_MACHINE, or a clone of the base OSMATES_MACOS_BASE names, as the macOS suite takes it (ADR-0112); the
// Windows machine is OSMATES_WINDOWS_MACHINE or a clone of the base OSMATES_WINDOWS_BASE names, as the Windows suite
// takes them. A system left out is a known issue of the run, which then does not cover it. Each phase ends with
// a suspend and a resume without a window, in the same boot (ADR-0064).
extension IntegrationTests {
    @Suite(.serialized) struct Unattended {
        let environment = IntegrationEnvironment.current

        enum Phase: String {
            case windowClosed = "A, the window closed"
            case displaysAsleep = "B, the displays asleep"
            case locked = "C, the screen locked with the displays on"
        }

        struct Machine {
            var name: String
            var system: GuestOperatingSystem
            var made: Bool
        }

        static let errorWithin = Duration.seconds(30)

        // A call that works, or fails within 30 s with what it said.
        func call(_ arguments: [String], in environment: IntegrationEnvironment) throws
            -> IntegrationEnvironment.Finished
        {
            let call = try IntegrationEnvironment.finished(environment.cli, arguments)
            print("Unattended: osmates \(arguments.joined(separator: " ")): status \(call.status) in \(call.took)")
            return call
        }

        // Works, or answers with a reason within 30 s.
        func expectsAnAnswer(
            _ call: IntegrationEnvironment.Finished, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
        ) {
            guard !call.worked else { return }
            #expect(call.took <= Self.errorWithin, "\(what) took \(call.took)", sourceLocation: sourceLocation)
            #expect(
                !call.errors.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(what) said nothing",
                sourceLocation: sourceLocation)
        }

        // Since the person's last input, from IOHIDSystem's HIDIdleTime in nanoseconds.
        static var idleSeconds: Double {
            let registry =
                (try? IntegrationEnvironment.run(URL(filePath: "/usr/sbin/ioreg"), ["-c", "IOHIDSystem", "-d", "4"]))
                ?? ""
            let idle = registry.firstMatch(of: /"HIDIdleTime" = (\d+)/).flatMap { Double($0.output.1) } ?? 0
            return idle / 1e9
        }

        static var onlineDisplays: [CGDirectDisplayID] {
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
            var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
            guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return [] }
            return Array(displays.prefix(Int(count)))
        }

        // What the machine's display shows the product, which DisplayProbe logs the same way.
        func logsTheDisplay(of machine: Machine, in phase: Phase, _ environment: IntegrationEnvironment) {
            let info = (try? environment.info(of: machine.name))?.display
            print(
                "Unattended \(phase.rawValue), \(machine.name): frame \(info.map { String($0.frame) } ?? "-"), "
                    + "undrawn \(info?.undrawn ?? "no")")
        }

        func machines(_ environment: IntegrationEnvironment) async throws -> [Machine] {
            let linux = "unattended-linux-\(UUID().uuidString.prefix(6).lowercased())"
            var machines = [Machine(name: linux, system: .linux, made: true)]
            do {
                // Ubuntu: Debian's cloud kernel leaves the EFI stub's screen and has no USB keyboard or pointer.
                try environment.run(
                    environment.cli, "vm", "create", linux, "--image", "ubuntu-26.04", "--memory", "2G", "--display",
                    "1280x800", "--user", "osmates")
                let macOS = MacOSBase.Settings.current
                if let mac = IntegrationEnvironment.setting("OSMATES_MACOS_MACHINE") {
                    machines.append(Machine(name: mac, system: .macOS, made: false))
                } else if let requested = macOS.base {
                    do {
                        guard let ipsw = macOS.ipsw else {
                            throw BaseRefused(description: "OSMATES_MACOS_BASE needs OSMATES_MACOS_IPSW")
                        }
                        let run = try await MacOSBase.run(ipsw, in: environment)
                        let (base, _) = try MacOSBase.resolve(requested, for: run, in: environment)
                        let name = "unattended-mac-\(UUID().uuidString.prefix(6).lowercased())"
                        // Before the clone, so that one whose answer was lost goes too.
                        machines.append(Machine(name: name, system: .macOS, made: true))
                        _ = try MacOSBase.clone(base.name, as: name, in: environment)
                    } catch let refused as BaseRefused {
                        Self.leavesOut("macOS", because: refused.description)
                    }
                } else {
                    Self.leavesOut("macOS", because: "neither OSMATES_MACOS_MACHINE nor OSMATES_MACOS_BASE is set")
                }
                let windows = WindowsRun.Settings.current
                if windows.base != nil || windows.machine != nil {
                    do {
                        let run = try await WindowsRun.prepare(in: environment)
                        machines.append(Machine(name: run.name, system: .windows, made: run.mode != .machine))
                    } catch let need as UnmetNeed {
                        Self.leavesOut("Windows", because: need.description)
                    }
                } else {
                    Self.leavesOut(
                        "Windows", because: "neither OSMATES_WINDOWS_BASE nor OSMATES_WINDOWS_MACHINE is set")
                }
            } catch {
                // The caller removes them only once this returns.
                for machine in machines where machine.made {
                    environment.remove(machine.name)
                }
                throw error
            }
            return machines
        }

        static func leavesOut(_ system: String, because reason: String) {
            print("Unattended: no \(system) machine, so this run does not cover \(system): \(reason).")
            withKnownIssue { Issue.record("Unattended ran without a \(system) machine: \(reason).") }
        }

        // Display sleep locks the screen only where the Mac asks for its password after it; sysadminctl says which on
        // standard error, "screenLock is off" or the delay.
        static var displaySleepLocks: (locks: Bool, said: String) {
            let status = try? IntegrationEnvironment.finished(
                URL(filePath: "/usr/sbin/sysadminctl"), ["-screenLock", "status"], timeout: .seconds(30))
            let said = (status.map { $0.errors + $0.output } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (said.contains("screenLock delay is"), said)
        }

        // One guest runs at a time on the Mac. A machine whose resume failed stays suspended, so its memory goes, and
        // the next phase starts it afresh.
        func stops(_ machine: Machine, in environment: IntegrationEnvironment) async {
            _ = try? call(["vm", "stop", machine.name, "--discard"], in: environment)
            _ = try? await environment.eventually(timeout: .seconds(120)) {
                try environment.info(of: machine.name).status.state.isFinal
            }
        }

        // Start without a window, sign in, a click and typed text checked in the guest, a screenshot, and exec; then
        // the machine stops.
        func runsTheSteps(on machine: Machine, in phase: Phase, _ environment: IntegrationEnvironment) async throws {
            do {
                try await steps(on: machine, in: phase, environment)
            } catch {
                await stops(machine, in: environment)
                throw error
            }
            await stops(machine, in: environment)
        }

        func steps(on machine: Machine, in phase: Phase, _ environment: IntegrationEnvironment) async throws {
            let started = try call(["vm", "start", machine.name, "--no-window", "--wait", "agent"], in: environment)
            #expect(started.worked, "\(phase.rawValue): \(machine.name) did not start: \(started.errors)")
            guard started.worked else { return }
            logsTheDisplay(of: machine, in: phase, environment)

            let signIn = try call(
                ["vm", "sign-in", machine.name] + (machine.system == .macOS ? ["--locked"] : []), in: environment)
            switch machine.system {
            case .linux, .freeBSD:
                #expect(!signIn.worked && signIn.took <= Self.errorWithin, "a sign-in without a password is refused")
            case .windows:
                #expect(signIn.worked && signIn.output.contains("Verified"), "\(signIn.output)\(signIn.errors)")
            case .macOS:
                expectsAnAnswer(signIn, "the sign-in")
            }

            try await checksInput(on: machine, in: phase, environment)

            let file = environment.workDirectory.appending(path: "\(machine.name)-\(phase).png")
            defer { try? FileManager.default.removeItem(at: file) }
            let screenshot = try call(["vm", "screenshot", machine.name, "--output", file.path], in: environment)
            expectsAnAnswer(screenshot, "the screenshot")
            if screenshot.worked {
                let display = try environment.info(of: machine.name).display
                let image = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap {
                    CGImageSourceCreateImageAtIndex($0, 0, nil)
                }
                #expect(image?.width == display?.width && image?.height == display?.height)
            } else {
                #expect(screenshot.errors.contains("macOS drew no frame"), "\(screenshot.errors)")
            }

            let program = machine.system == .windows ? ["cmd.exe", "/c", "ver"] : ["true"]
            let exec = try call(["vm", "exec", machine.name, "--"] + program, in: environment)
            #expect(exec.worked, "\(phase.rawValue): exec on \(machine.name): \(exec.errors)")
            logsTheDisplay(of: machine, in: phase, environment)
            try resumes(machine, in: phase, environment)
        }

        // `vm suspend`, then `vm start --no-window --wait agent` resumes the machine, whose exec answers in the same boot.
        // A refusal for a configuration Virtualization.framework cannot save, or for memory it would not load
        // (ADR-0079 point 13), is a known issue of the run; any other failure is an issue.
        func resumes(_ machine: Machine, in phase: Phase, _ environment: IntegrationEnvironment) throws {
            let before = try bootMark(of: machine, environment)
            let suspended = try call(["vm", "suspend", machine.name], in: environment)
            guard suspended.worked else {
                let said: Comment = "\(phase.rawValue): \(machine.name) did not suspend: \(suspended.errors)"
                if Self.refusals.contains(where: suspended.errors.contains) {
                    withKnownIssue("Virtualization.framework does not save every machine") { Issue.record(said) }
                } else {
                    Issue.record(said)
                }
                return
            }
            let resumed = try call(["vm", "start", machine.name, "--no-window", "--wait", "agent"], in: environment)
            expectsAnAnswer(resumed, "the resume")
            #expect(resumed.worked, "\(phase.rawValue): \(machine.name) did not resume: \(resumed.errors)")
            guard resumed.worked else { return }
            #expect(resumed.output.contains("Resuming"), "\(resumed.output)")
            let program = machine.system == .windows ? ["cmd.exe", "/c", "ver"] : ["true"]
            let exec = try call(["vm", "exec", machine.name, "--"] + program, in: environment)
            #expect(exec.worked, "\(phase.rawValue): exec on \(machine.name) after its resume: \(exec.errors)")
            #expect(exec.took <= Self.errorWithin, "\(phase.rawValue): exec after the resume took \(exec.took)")
            let after = try bootMark(of: machine, environment)
            switch machine.system {
            case .windows:
                #expect(
                    (Int64(after) ?? 0) >= (Int64(before) ?? .max),
                    "\(phase.rawValue): Windows' uptime \(before) ms, then \(after) ms")
            case .linux, .macOS, .freeBSD:
                #expect(after == before, "\(phase.rawValue): \(machine.name) booted: \(before), then \(after)")
            }
            logsTheDisplay(of: machine, in: phase, environment)
        }

        // SuspendRefusal's `unsupported` and `memoryRefused`, as the worker words them.
        static let refusals = [
            "Virtualization.framework cannot save this machine's configuration",
            "Virtualization.framework does not load the saved memory",
        ]

        // Linux's and macOS's boot ID, Windows' uptime in milliseconds.
        func bootMark(of machine: Machine, _ environment: IntegrationEnvironment) throws -> String {
            switch machine.system {
            case .linux: try environment.guestOutput(machine.name, "cat", "/proc/sys/kernel/random/boot_id")
            case .macOS: try environment.guestOutput(machine.name, "sysctl", "-n", "kern.bootsessionuuid")
            case .freeBSD: try environment.guestOutput(machine.name, "sysctl", "-n", "kern.boottime")
            case .windows:
                try environment.guestOutput(
                    machine.name, "powershell.exe", "-NoProfile", "-Command", "[Environment]::TickCount")
            }
        }

        // The guest's own record of input: Linux's evdev, macOS's HIDIdleTime, Windows' GetLastInputInfo.
        func checksInput(on machine: Machine, in phase: Phase, _ environment: IntegrationEnvironment) async throws {
            switch machine.system {
            case .linux:
                let reader = try IntegrationEnvironment.run(
                    environment.cli,
                    ["vm", "exec", "--detach", machine.name, "--", "python3", "-c", Self.evdevReader])
                let job = try #require(reader.firstMatch(of: /job-[0-9a-f]+/).map { String($0.output) })
                defer { _ = try? environment.run(environment.cli, "job", "cancel", job) }
                try await Task.sleep(for: .seconds(2))
                let typed = try call(["vm", "type", machine.name, "--method", "keys", "dv"], in: environment)
                let clicked = try call(["vm", "click", machine.name, "10", "10"], in: environment)
                expectsAnAnswer(typed, "the typing")
                expectsAnAnswer(clicked, "the click")
                try await Task.sleep(for: .seconds(2))
                let seen = try environment.run(environment.cli, "job", "output", job)
                print(
                    "Unattended \(phase.rawValue), \(machine.name): the guest read \(seen.split(separator: "\n").count) events"
                )
                if typed.worked { #expect(seen.contains("key"), "the guest saw no key: \(seen)") }
                if clicked.worked { #expect(seen.contains("button"), "the guest saw no click: \(seen)") }
            case .macOS:
                let typed = try call(["vm", "key", machine.name, "shift"], in: environment)
                expectsAnAnswer(typed, "the key")
                let idle = try environment.guestOutput(
                    machine.name, "/bin/sh", "-c",
                    "ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'")
                if typed.worked { #expect((Int(idle) ?? .max) < 5, "HIDIdleTime \(idle) s") }
            case .windows:
                // PowerShell's Add-Type compiles for up to 12 s after a sign-in, so the watcher is ready before the key.
                let watcher = try IntegrationEnvironment.run(
                    environment.cli,
                    [
                        "vm", "exec", "--detach", machine.name, "--desktop", "--", "powershell.exe", "-NoProfile",
                        "-Command", Self.inputWatcher,
                    ])
                let job = try #require(watcher.firstMatch(of: /job-[0-9a-f]+/).map { String($0.output) })
                defer { _ = try? environment.run(environment.cli, "job", "cancel", job) }
                let started = ContinuousClock.now
                let ready = try await environment.eventually(timeout: .seconds(60)) {
                    try jobLines(job, environment).contains("ready")
                }
                print(
                    "Unattended \(phase.rawValue), \(machine.name): the input watcher ready in \(ContinuousClock.now - started)"
                )
                #expect(ready, "the watcher did not start: \((try? jobLines(job, environment)) ?? [])")
                guard ready else { return }
                let typed = try call(["vm", "key", machine.name, "shift"], in: environment)
                expectsAnAnswer(typed, "the key")
                guard typed.worked else { return }
                let seen = try await environment.eventually(timeout: .seconds(10)) {
                    try jobLines(job, environment).contains("input")
                }
                #expect(seen, "GetLastInputInfo did not change after the key")
            case .freeBSD:
                Issue.record("\(machine.name): the unattended suite has no FreeBSD machine")
            }
        }

        func jobLines(_ job: String, _ environment: IntegrationEnvironment) throws -> [String] {
            try environment.run(environment.cli, "job", "output", job).split(whereSeparator: \.isNewline).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
        }

        // Prints `key` or `button` for each press the guest's input devices report.
        static let evdevReader = """
            import glob, os, select, struct
            fds = [os.open(p, os.O_RDONLY | os.O_NONBLOCK) for p in glob.glob('/dev/input/event*')]
            size = struct.calcsize('llHHi')
            while True:
                for fd in select.select(fds, [], [], 1)[0]:
                    data = os.read(fd, size * 64)
                    for i in range(0, len(data) - size + 1, size):
                        _, _, kind, code, value = struct.unpack('llHHi', data[i:i + size])
                        if kind == 1 and value == 1:
                            print('button' if code >= 0x100 else 'key', code, flush=True)
            """

        // Prints `ready` with GetLastInputInfo's time noted, then `input` once it changes, for up to a minute.
        static let inputWatcher = """
            Add-Type -Namespace OSMates -Name Input -MemberDefinition @'
            [StructLayout(LayoutKind.Sequential)] public struct Info { public uint Size; public uint Time; }
            [DllImport("user32.dll")] public static extern bool GetLastInputInfo(ref Info info);
            '@
            $i = New-Object OSMates.Input+Info; $i.Size = 8; [OSMates.Input]::GetLastInputInfo([ref]$i) | Out-Null
            $before = $i.Time; 'ready'
            for ($n = 0; $n -lt 600; $n++) {
                Start-Sleep -Milliseconds 100
                [OSMates.Input]::GetLastInputInfo([ref]$i) | Out-Null
                if ($i.Time -ne $before) { 'input'; break }
            }
            """

        @Test(
            .enabled(if: IntegrationEnvironment.setting("OSMATES_UNATTENDED") == "1", "Set OSMATES_UNATTENDED=1."),
            .timeLimit(.minutes(120)))
        func runsWithoutAnyoneAtTheMac() async throws {
            let environment = try #require(environment)
            let machines = try await machines(environment)
            defer {
                for machine in machines where machine.made {
                    environment.remove(machine.name)
                }
            }

            for machine in machines {
                await stops(machine, in: environment)
            }
            for machine in machines {
                try await runsTheSteps(on: machine, in: .windowClosed, environment)
            }

            guard Self.idleSeconds >= 600 else {
                print(
                    "Unattended: phases B and C skipped: someone used the Mac \(Int(Self.idleSeconds)) s ago; the resume is "
                        + "not proven there")
                return
            }
            try IntegrationEnvironment.run(URL(filePath: "/usr/bin/pmset"), ["displaysleepnow"])
            try await Task.sleep(for: .seconds(5))
            #expect(Self.onlineDisplays.allSatisfy { CGDisplayIsAsleep($0) != 0 }, "a display is awake")
            for machine in machines {
                try await runsTheSteps(on: machine, in: .displaysAsleep, environment)
            }

            guard IntegrationEnvironment.setting("OSMATES_UNATTENDED_LOCKED") == "1" else {
                print("Unattended: phase C skipped: OSMATES_UNATTENDED_LOCKED is not 1; the resume is not proven there")
                return
            }
            let lock = Self.displaySleepLocks
            guard lock.locks else {
                print("Unattended: phase C skipped: display sleep does not lock this Mac (sysadminctl: \(lock.said)).")
                withKnownIssue {
                    Issue.record("Unattended's locked phase did not run: display sleep does not lock this Mac.")
                }
                return
            }
            let awake = Process()
            awake.executableURL = URL(filePath: "/usr/bin/caffeinate")
            awake.arguments = ["-u", "-t", "600"]
            try awake.run()
            defer { awake.terminate() }
            try await Task.sleep(for: .seconds(5))
            #expect(Self.onlineDisplays.allSatisfy { CGDisplayIsAsleep($0) == 0 }, "a display is asleep")
            for machine in machines {
                try await runsTheSteps(on: machine, in: .locked, environment)
            }
        }
    }
}

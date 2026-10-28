import AppKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// WE-03 part 3: `vm suspend` saves the machine while Notepad holds typed text, `vm stop` refuses it, a restart of
// osmatesd lists it suspended, `vm start` resumes it with the text, its uptime, its generation and its clock set, and
// the worker's Quit, the Dock's, suspends it again (ADR-0064).
extension IntegrationTests.Windows {
    func suspendsAndResumes(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        defer { _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"]) }
        _ = try? environment.exec(name, ["taskkill.exe", "/f", "/im", "Notepad.exe"])
        _ = try environment.exec(
            name, ["explorer.exe", "shell:AppsFolder\\Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"],
            options: ["--desktop"])
        _ = try await notepadsDocument(name, in: environment)
        _ = try await turnsNotepadsSpellCheckOff(name, in: environment)
        let text = SeededText.printable(count: 100, seed: 6500)
        let document = try await notepadsDocument(name, in: environment)
        _ = try environment.act(name, document.ref, "set-value", "")
        _ = try environment.act(name, document.ref, "focus")
        try environment.run(environment.cli, "vm", "type", name, "--method", "keys", text)
        let typed = try await settledText(of: document, in: name, environment: environment)
        #expect(typed == text, "typed before the suspend: \(Self.firstDifference(typed, text))")
        let generation = try generation(of: name, in: environment)
        let uptime = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))

        let clock = ContinuousClock()
        let saving = clock.now
        let suspended = try environment.run(environment.cli, "vm", "suspend", name)
        let saved = clock.now - saving
        #expect(suspended.contains("Suspended \(name)") && suspended.contains("flushed first"), "\(suspended)")
        let info = try environment.info(of: name)
        #expect(info.status.state == .suspended && info.status.suspension?.flushed == true, "\(info.status)")
        let refusal = environment.failure(["vm", "stop", name])
        #expect(
            refusal?.contains("--discard") == true && refusal?.contains("discard_memory") == true, "\(refusal ?? "")")

        try environment.run(
            URL(filePath: "/bin/launchctl"), "kickstart", "-k", "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.virtualMachines().first { $0.name == name }?.state == .suspended
            }, "listed suspended after osmatesd restarted")

        try await run.keepsOneGuest(starting: name)
        let mark = try environment.lastEvent(of: name)
        let resuming = clock.now
        let started = try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let resumed = clock.now - resuming
        print("The suspend took \(saved), the resume until the agent answered \(resumed).")
        #expect(started.contains("Resuming \(name) from memory saved"), "\(started)")
        let gic = try environment.event("the GIC through", of: name, after: mark)
        #expect(try environment.event("resumed from memory saved", of: name, after: mark) != nil && gic != nil)
        let kept = try await settledText(
            of: try await notepadsDocument(name, in: environment), in: name, environment: environment)
        #expect(kept == text, "Notepad after the resume: \(Self.firstDifference(kept, text))")
        let later = try #require(Int64(powerLog("[Environment]::TickCount", of: name, in: environment)))
        let since = Int64((clock.now - saving) / .milliseconds(1))
        #expect(later >= uptime && later - uptime < since + 30_000, "uptime \(uptime) ms, then \(later) ms")
        #expect(try self.generation(of: name, in: environment) == generation, "a resume keeps the VM generation")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let utc = try powerLog("[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()", of: name, in: environment)
                return abs((Int64(utc) ?? 0) - Int64(Date.now.timeIntervalSince1970 * 1000)) < 2000
            }, "the guest's clock set after the resume")

        // The Dock's Quit sends the worker this quit, which suspends without a question under the Suspend choice
        // (ADR-0091).
        try await QuitChoiceDefault.with(QuitChoiceDefault.suspend, in: environment) {
            let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
            #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.info(of: name).status.state == .suspended
                }, "the worker's quit suspends")
        }
        try await run.keepsOneGuest(starting: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let again = try await settledText(
            of: try await notepadsDocument(name, in: environment), in: name, environment: environment)
        #expect(again == text, "Notepad after the quit's resume: \(Self.firstDifference(again, text))")
    }
}

extension IntegrationTests {
    // WE-03 part 3 on Virtualization.framework: a Debian machine suspends through `vm suspend` and its worker's quit and
    // resumes where it was, also after osmatesd restarted; `vm stop --discard` throws the memory away (ADR-0064). The
    // worker's quit does what the Quit setting says, and asks under Ask (ADR-0091).
    @Suite struct Suspend {
        let environment = IntegrationEnvironment.current

        // A machine from a spec file suspends where its spec names a place: not without the room for its memory on
        // that place's volume, by `vm suspend` or a quit, never booted over its suspension, which leaves it suspended,
        // resumed by a spec that names it, and discarded by `vm stop --discard` (point 18).
        @Test(.timeLimit(.minutes(15)))
        func suspendsAMachineFromASpecFile() async throws {
            let environment = try #require(environment)
            let unique = UUID().uuidString.prefix(8).lowercased()
            let name = "it-spec-suspend-\(unique)"
            var machine = try environment.makeMachine(named: name)
            func write() throws { try JSONEncoder().encode(machine.spec).write(to: machine.url) }
            func state() throws -> VirtualMachineState? { try environment.status(of: machine.spec)?.state }
            defer { _ = try? environment.run(environment.cli, "vm", "stop", name, "--force") }

            // 1 GB holds less than the machine's 512 MiB and 1 GiB more.
            let small = try ImageVolume.attach(
                size: "1g", named: "osmates-suspend-\(unique)",
                at: environment.workDirectory.appending(path: "suspend-\(unique).dmg"))
            defer { small.eject() }
            machine.spec.suspension = small.mountPoint.appending(path: "suspended", directoryHint: .isDirectory)
            try write()
            try environment.start(machine)
            #expect(try await environment.eventually { try state() == .running })
            let refusal = environment.failure(["vm", "suspend", name])
            #expect(refusal?.contains("saving the machine's memory needs") == true, "\(refusal ?? "")")
            #expect(try state() == .running, "a refused suspend leaves the machine running")
            // A quit's chosen suspend that fails keeps the machine, and a stop ends the worker with its alert (ADR-0091).
            let worker = try await QuitChoiceDefault.with(QuitChoiceDefault.suspend, in: environment) {
                let worker = try #require(try environment.status(of: machine.spec)?.workerProcessIdentifier)
                let quitting = Date.now
                #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
                #expect(
                    try await environment.eventually(timeout: .seconds(30)) {
                        try environment.workerLog(of: name, since: quitting).contains {
                            $0.contains("The quit's suspend failed, so the machine stays")
                        }
                    }, "the quit's suspend fails")
                return worker
            }
            #expect(try state() == .running, "a failed quit leaves the machine running")
            #expect(NSRunningApplication(processIdentifier: worker)?.isTerminated == false)
            try environment.run(environment.cli, "vm", "stop", name, "--force")
            #expect(try await environment.eventually(timeout: .seconds(60)) { try state() == .stopped })
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    NSRunningApplication(processIdentifier: worker) == nil
                }, "the stop ends the worker and its alert")

            let place = environment.workDirectory.appending(path: "\(name)-suspended", directoryHint: .isDirectory)
            machine.spec.suspension = place
            try write()
            try environment.start(machine)
            #expect(try await environment.eventually { try state() == .running })
            let suspended = try environment.run(environment.cli, "vm", "suspend", name)
            #expect(suspended.contains("Suspended \(name)"), "\(suspended)")
            #expect(try state() == .suspended)
            #expect(FileManager.default.fileExists(atPath: place.appending(path: "suspension.json").path))
            // The spec has no identifier file, and the framework restores memory only into the saved identifier.
            #expect(
                FileManager.default.fileExists(atPath: SavedStateFiles(url: place).machineIdentifier.path),
                "the suspension keeps the machine's identifier")

            try environment.start(machine)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    let status = try environment.status(of: machine.spec)
                    return status?.state == .suspended && status?.detail?.contains("savedState") == true
                        && status?.detail?.contains("--discard") == true
                }, "a cold start over the suspension is refused, and the machine stays suspended")

            machine.spec.savedState = .suspension
            try write()
            let mark = try environment.lastEvent(of: machine.spec)
            try environment.start(machine)
            #expect(try await environment.eventually(timeout: .seconds(60)) { try state() == .running })
            #expect(try environment.event("resumed from memory saved", of: machine.spec, after: mark) != nil)
            #expect(!FileManager.default.fileExists(atPath: place.path), "the suspension went once its memory was read")

            try environment.run(environment.cli, "vm", "suspend", name)
            #expect(try state() == .suspended)
            let discarded = try environment.run(environment.cli, "vm", "stop", name, "--discard")
            #expect(discarded.contains("Discarded \(name)'s saved memory"), "\(discarded)")
            #expect(try state() == .stopped)
            #expect(!FileManager.default.fileExists(atPath: place.path), "the discard took the suspension away")
        }

        @Test(.timeLimit(.minutes(30)))
        func suspendsAndResumesADebianMachine() async throws {
            let environment = try #require(environment)
            let name = "it-suspend-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            func guest(_ command: String) throws -> String {
                try environment.guestOutput(name, "sh", "-c", command)
            }
            let boot = try guest("cat /proc/sys/kernel/random/boot_id")
            // In a session of its own: vm exec's end takes its process group with it (ADR-0032).
            _ = try guest(
                "setsid -f sh -c 'i=0; while true; do i=$((i+1)); echo $i > /root/count; sleep 1; done' "
                    + ">/dev/null 2>&1")
            try #require(
                try await environment.eventually(timeout: .seconds(10)) {
                    (Int(try guest("cat /root/count")) ?? 0) >= 3
                }, "the count runs past vm exec")
            let counted = try #require(Int(try guest("cat /root/count")))

            let suspended = try environment.run(environment.cli, "vm", "suspend", name)
            #expect(suspended.contains("Suspended \(name)"), "\(suspended)")
            #expect(try environment.info(of: name).status.state == .suspended)
            let refusal = environment.failure(["vm", "stop", name])
            #expect(refusal?.contains("--discard") == true, "\(refusal ?? "")")
            for command in [["vm", "exec", name, "--", "true"], ["vm", "resume", name]] {
                let refused = environment.failure(command)
                #expect(
                    refused?.contains("`osmates vm start \(name)` (vm_start) resumes it") == true
                        && refused?.contains("`osmates vm stop \(name) --discard`") == true, "\(refused ?? "")")
            }
            try environment.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).status.state == .suspended
                }, "listed suspended after osmatesd restarted")

            let mark = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") == boot, "resumed, not booted")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    (Int(try guest("cat /root/count")) ?? 0) > counted
                }, "the count goes on")
            #expect(try environment.event("resumed from memory saved", of: name, after: mark) != nil)
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    let guestTime = try #require(Double(try guest("date +%s")))
                    return abs(guestTime - Date.now.timeIntervalSince1970) < 2
                }, "the guest's clock set after the resume")

            let beforeQuit = try #require(Int(try guest("cat /root/count")))
            try await QuitChoiceDefault.with(QuitChoiceDefault.suspend, in: environment) {
                let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
                #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        try environment.info(of: name).status.state == .suspended
                    }, "the worker's quit suspends")
            }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") == boot, "resumed after the quit")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    (Int(try guest("cat /root/count")) ?? 0) > beforeQuit
                }, "the count goes on after the quit")

            // A revert of a suspended machine to a snapshot with memory discards the suspension and resumes the snapshot.
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            _ = try guest("echo after > /root/after && sync")
            try environment.run(environment.cli, "vm", "suspend", name)
            let reverting = try environment.lastEvent(of: name)
            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            #expect(try guest("test -e /root/after && echo present || echo absent") == "absent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") == boot, "the snapshot's memory, not a boot")
            #expect(try environment.event("its saved memory was discarded", of: name, after: reverting) != nil)
            #expect(try environment.event("resumed from memory saved", of: name, after: reverting) != nil)
            try environment.run(environment.cli, "snapshot", "delete", name, "warm")

            try environment.run(environment.cli, "vm", "suspend", name)
            let discarded = try environment.run(environment.cli, "vm", "stop", name, "--discard")
            #expect(discarded.contains("Discarded \(name)'s saved memory"), "\(discarded)")
            #expect(try environment.info(of: name).status.state == .stopped)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let booted = try guest("cat /proc/sys/kernel/random/boot_id")
            #expect(booted != boot, "booted after the discard")

            try await QuitChoiceDefault.with(QuitChoiceDefault.shutDown, in: environment) {
                let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
                #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        try environment.info(of: name).status.state == .stopped
                    }, "the worker's quit shuts the machine down")
                let detail = try environment.info(of: name).status.detail
                #expect(detail?.contains("power cut") != true, "the guest shut down: \(detail ?? "")")
            }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try guest("cat /proc/sys/kernel/random/boot_id") != booted, "booted after the quit's shutdown")

            // The library's Linux machines have no window, so the worker asks in an alert, and takes no focus for a
            // quit from another process.
            try await QuitChoiceDefault.with(nil, in: environment) {
                let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
                let quitting = Date.now
                #expect(NSRunningApplication(processIdentifier: worker)?.terminate() == true)
                #expect(
                    try await environment.eventually(timeout: .seconds(10)) {
                        try environment.workerLog(of: name, since: quitting).contains {
                            $0.contains("Asks whether to suspend or shut down") && $0.contains("alert")
                                && $0.contains("process")
                        }
                    }, "the worker asks in its alert")
                #expect(
                    NSRunningApplication(processIdentifier: worker)?.isActive == false, "the question takes no focus")
                try await Task.sleep(for: .seconds(10))
                #expect(try environment.info(of: name).status.state == .running, "the question keeps the machine")
                #expect(try guest("echo asked") == "asked")
                #expect(NSRunningApplication(processIdentifier: worker)?.isTerminated == false)
                try environment.run(environment.cli, "vm", "stop", name)
                #expect(
                    try await environment.eventually(timeout: .seconds(60)) {
                        NSRunningApplication(processIdentifier: worker) == nil
                    }, "the stop ends the question and the worker")
            }
        }
    }
}

extension IntegrationTests.HypervisorEngine {
    // WE-03 part 3 on the engine: Linux writes, hashes and counts on its NVMe disk without a pause up to the suspend.
    // The suspend keeps the disk's queued requests in the saved state, not in a copy of the disk, and the resume carries
    // them out on the same disk: every file reads back as written, the count goes on in the same boot, CLOCK_MONOTONIC
    // skips the time suspended, CLOCK_MONOTONIC_RAW never goes back from one vCPU to another, the TPM's PCRs stay, and
    // the network gives an address again. A start without `savedState` is refused first (ADR-0064 points 15, 16, 18).
    @Test(.timeLimit(.minutes(15)))
    func suspendsAndResumesLinuxWritingToItsDisk() async throws {
        let environment = try #require(environment)
        let work = environment.workDirectory.appending(
            path: "engine-suspend-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let place = work.appending(path: "suspended", directoryHint: .isDirectory)
        // Debian's shim boots with the firmware's 2011 keys, so that the firmware measures the boot into the TPM.
        let (spec, files) = try await environment.startEngineLinux(
            named: "engine-suspend", image: "debian-13", firmware: .edk2SecureBoot, tpm: true,
            running: Self.writingProbe, network: .nat(macAddress: try #require(MACAddress("02:05:a7:de:00:f0"))),
            cpuCount: 4, files: work, suspension: place)
        defer {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        defer { environment.stop(spec) }
        defer {
            if (try? environment.status(of: spec)?.state) == .suspended {
                _ = try? environment.run(environment.cli, "vm", "stop", spec.id.description, "--discard")
            }
        }
        func state() throws -> VirtualMachineState? { try environment.status(of: spec)?.state }
        func console() -> String { environment.console(of: spec) }

        try #require(
            try await environment.eventually(timeout: .seconds(300)) { WritingProbe.checks(in: console()).count >= 2 },
            "\(console().suffix(3000))")
        let clock = ContinuousClock()
        let saving = clock.now
        let suspended = try environment.run(environment.cli, "vm", "suspend", spec.id.description)
        let saved = clock.now - saving
        #expect(suspended.contains("Suspended \(spec.name)"), "\(suspended)")
        #expect(try state() == .suspended)
        #expect(FileManager.default.fileExists(atPath: place.appending(path: "suspension.json").path))
        let before = WritingProbe.lines(in: console())
        let checked = WritingProbe.checks(in: console())
        let last = try #require(before.last)
        let lastCheck = try #require(checked.last)
        #expect(checked.allSatisfy { $0.bad == "none" }, "\(checked)")
        let tpm = WritingProbe.tpmFacts(in: console())
        if lastCheck.pcrs == "nodevice" {
            Attachment.record(console(), named: "\(spec.name)-console.txt")
            // The engine's TPM is FIFO (TPM2 start method 6, MSFT0101). Debian's generic kernel 6.12.113+deb13-arm64,
            // in the catalog since d5a3f0a3 (2026-10-27), builds no tpm_tis; genericcloud's 6.12.113+deb13-cloud-arm64
            // bound it on 2026-10-25, and Ubuntu 26.04's 7.0 binds it with a sha256 bank (probed on 2026-10-28).
            withKnownIssue(
                "Debian 13's generic kernel has no tpm_tis, so the engine TPM's PCRs go unchecked across the suspend"
            ) {
                Issue.record("no /sys/class/tpm/tpm0: \(tpm.joined(separator: "; "))")
            }
        } else if lastCheck.pcrs.hasPrefix("unreadable") {
            Attachment.record(console(), named: "\(spec.name)-console.txt")
            Issue.record("the PCRs, \(lastCheck.pcrs): \(tpm.joined(separator: "; "))")
        }

        let specFile = work.appending(path: "spec.json")
        try environment.run(environment.cli, "vm", "start", specFile.path)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let status = try environment.status(of: spec)
                return status?.state == .suspended && status?.detail?.contains("savedState") == true
                    && status?.detail?.contains("--discard") == true
            }, "a start without savedState is refused, and the machine stays suspended")
        #expect(FileManager.default.fileExists(atPath: place.appending(path: "suspension.json").path))
        #expect(try await environment.eventually(timeout: .seconds(60)) { environment.workers(of: spec.id).isEmpty })

        var resuming = spec
        resuming.savedState = .suspension
        try JSONEncoder().encode(resuming).write(to: specFile)
        let mark = try environment.lastEvent(of: spec)
        let started = clock.now
        try environment.run(environment.cli, "vm", "start", specFile.path)
        // A line of the probe's after the resume has a higher count than any it wrote before.
        let seen = max(last.count, lastCheck.count)
        try #require(
            try await environment.eventually(timeout: .seconds(120)) {
                WritingProbe.checks(in: console()).contains { $0.count > seen }
            }, "\(console().suffix(3000))")
        let wentOn = clock.now - started
        #expect(try state() == .running)
        #expect(try environment.event("resumed from memory saved", of: spec, after: mark) != nil)
        #expect(try environment.event("the GIC through", of: spec, after: mark) != nil)
        #expect(!FileManager.default.fileExists(atPath: place.path), "the suspension went once its state loaded")

        let after = WritingProbe.lines(in: console()).filter { $0.count > seen }
        let first = try #require(after.first)
        let check = try #require(WritingProbe.checks(in: console()).first { $0.count > seen })
        let skipped = Duration.nanoseconds(Int64(first.monotonic) - Int64(last.monotonic))
        print(
            "The engine's suspend took \(saved), the resume until the probe checked its files again \(wentOn); "
                + "CLOCK_MONOTONIC moved \(skipped) between the probe's lines a second apart across it.")
        #expect(first.boot == last.boot, "resumed, not booted")
        #expect(skipped < .seconds(3), "CLOCK_MONOTONIC moved \(skipped) across the suspend")
        #expect((before + after).allSatisfy { $0.backwards == 0 }, "\((before + after).map(\.backwards))")
        #expect(check.bad == "none" && check.files >= lastCheck.files, "\(check)")
        #expect(check.pcrs == lastCheck.pcrs, "the PCRs, before: \(lastCheck.pcrs), after: \(check.pcrs)")
        #expect(
            try await environment.eventually(timeout: .seconds(90)) {
                WritingProbe.lines(in: console()).last.map { $0.count > seen && $0.address != "none" } == true
            }, "an address after the link's bounce: \(WritingProbe.lines(in: console()).suffix(3))")
        #expect(!console().contains("I/O error"), "\(console().suffix(3000))")
    }

    // The canary of `MINCORE_PAGED_OUT`: the first save meets pages the Mac compressed or swapped (ADR-0064 point 21).
    @Test(.timeLimit(.minutes(25)))
    func suspendsLinuxOnTheEngineInARow() async throws {
        let environment = try #require(environment)
        let work = environment.workDirectory.appending(
            path: "engine-memory-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let place = work.appending(path: "suspended", directoryHint: .isDirectory)
        let (spec, files) = try await environment.startEngineLinux(
            named: "engine-memory", image: "debian-13", running: Self.memoryProbe, network: nil, cpuCount: 4,
            memorySize: 2 << 30, files: work, suspension: place)
        defer {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        defer { environment.stop(spec) }
        defer {
            if (try? environment.status(of: spec)?.state) == .suspended {
                _ = try? environment.run(environment.cli, "vm", "stop", spec.id.description, "--discard")
            }
        }
        func console() -> String { environment.console(of: spec) }
        try #require(
            try await environment.eventually(timeout: .seconds(300)) { MemoryProbe.rounds(in: console()).count >= 3 },
            "\(console().suffix(3000))")
        let specFile = work.appending(path: "spec.json")
        var resuming = spec
        resuming.savedState = .suspension
        let clock = ContinuousClock()
        var timings: [String] = []
        for cycle in 1...5 {
            if cycle == 1 {
                try await pushesTheWorkerOut(of: spec, environment)
            }
            let since = Date.now
            let saving = clock.now
            let suspended = try environment.run(environment.cli, "vm", "suspend", spec.id.description)
            let saved = clock.now - saving
            #expect(suspended.contains("Suspended \(spec.name)"), "cycle \(cycle): \(suspended)")
            #expect(try environment.status(of: spec)?.state == .suspended, "cycle \(cycle)")
            let last = try #require(MemoryProbe.rounds(in: console()).last, "cycle \(cycle)")

            try JSONEncoder().encode(resuming).write(to: specFile)
            let started = clock.now
            try environment.run(environment.cli, "vm", "start", specFile.path)
            try #require(
                try await environment.eventually(timeout: .seconds(120)) {
                    MemoryProbe.rounds(in: console()).contains { $0.count > last.count }
                }, "cycle \(cycle): \(console().suffix(3000))")
            let wentOn = clock.now - started
            let next = try #require(MemoryProbe.rounds(in: console()).first { $0.count > last.count })
            #expect(next.count == last.count + 1 && next.boot == last.boot, "cycle \(cycle): \(last), then \(next)")
            #expect(!FileManager.default.fileExists(atPath: place.path), "cycle \(cycle): the suspension went")
            // The suspending worker logged its save and has exited since.
            let lines = (try? environment.workersLog(of: spec.name, since: since)) ?? []
            let written = lines.lazy.compactMap { $0.firstMatch(of: /Saved \S+'s memory, (\d+) MiB written/) }.first
            #expect(written != nil, "cycle \(cycle): the worker's save line")
            timings.append("\(saved) to suspend \(written.map { "\($0.1) MiB" } ?? "?"), \(wentOn) to the next round")
        }
        let resumed = MemoryProbe.rounds(in: console()).count
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                MemoryProbe.rounds(in: console()).count >= resumed + 2
            }, "two rounds after the last resume")
        let rounds = MemoryProbe.rounds(in: console())
        #expect(rounds.allSatisfy { $0.isWhole }, "\(rounds.filter { !$0.isWhole })")
        print("The engine's memory probe across 5 suspends: \(timings.joined(separator: "; ")).")
    }

    // As GuestMemory squeezes: only once nobody has used the Mac for 10 minutes, with no memory pressure and 5 GiB to
    // spare (ADR-0073); a Mac in use leaves the bit unchecked, a known issue. The guest stands still meanwhile, so the
    // pages pushed out stay out until the suspend reads them.
    func pushesTheWorkerOut(of spec: VirtualMachineSpec, _ environment: IntegrationEnvironment) async throws {
        let pressure = HostMemorySqueeze.Pressure()
        guard try await HostMemorySqueeze.waitForCalm(idle: 600, within: .seconds(30), pressure: pressure) else {
            withKnownIssue("MINCORE_PAGED_OUT's canary squeezes only a calm Mac nobody uses") {
                Issue.record(
                    "no squeeze: the Mac was used \(Int(HostMemorySqueeze.idleSeconds)) s ago, or short of memory")
            }
            return
        }
        let worker = try #require(environment.workers(of: spec.id).first, "the engine's worker")
        try environment.run(environment.cli, "vm", "pause", spec.id.description)
        let squeeze = try HostMemorySqueeze.squeeze(worker, pressure: pressure, until: 1 << 30)
        let pushed = try HostMemorySqueeze.pushedOut(of: worker)
        print(
            "The squeeze ended at \(squeeze.ended) after \(Int(squeeze.seconds)) s with \(squeeze.allocated >> 20) MiB; "
                + "the worker had \(pushed >> 20) MiB compressed or swapped before its suspend.")
        #expect(pushed > 0, "the canary needs pages pushed out: \(squeeze)")
    }

    // Keeps 1,024 chunks of 1 MiB, every fourth half zeros, rewrites a random eighth each round from the round's count
    // and checks every chunk against the digest it was written with; a chunk that differs is BAD.
    static let memoryProbe = #"""
        exec python3 -u - <<'PROBE'
        import hashlib, random

        def say(line):
            with open("/dev/ttyAMA0", "w") as console:
                console.write(line + "\n")

        boot = open("/proc/sys/kernel/random/boot_id").read().strip()
        size, count = 1 << 20, 1024
        chunks = [bytearray(size) for _ in range(count)]
        sums = [hashlib.sha1(chunk).digest() for chunk in chunks]
        picker = random.Random(6464)
        counter = 0
        while True:
            counter += 1
            for index in (range(count) if counter == 1 else picker.sample(range(count), count // 8)):
                data = random.Random(counter * count + index).randbytes(size // 2 if index % 4 == 0 else size)
                chunks[index][:len(data)] = data
                sums[index] = hashlib.sha1(chunks[index]).digest()
            bad = [str(index) for index in range(count) if hashlib.sha1(chunks[index]).digest() != sums[index]]
            say(f"MEMORY count={counter} boot={boot} " + ("BAD=" + ",".join(bad[:16]) if bad else "OK"))
        PROBE
        """#

    // Writes 1 MiB files with fsync without a pause, reads every one back from the disk every 5 seconds, and reads
    // CLOCK_MONOTONIC_RAW on each vCPU in turn after every write. agetty hangs up the serial port when it starts, which
    // voids an open handle, so each line opens it again.
    static let writingProbe = #"""
        exec python3 -u - <<'PROBE'
        import hashlib, os, subprocess, time

        folder = "/var/lib/osmates-probe"
        os.makedirs(folder, exist_ok=True)
        boot = open("/proc/sys/kernel/random/boot_id").read().strip()
        cpus = sorted(os.sched_getaffinity(0))

        def say(line):
            with open("/dev/ttyAMA0", "w") as console:
                console.write(line + "\n")

        def listed(folder):
            try:
                return " ".join(sorted(os.listdir(folder)))
            except OSError as error:
                return f"none-{error.errno}"

        def tpm_facts():
            say(f"TPMFACT /sys/class/tpm: {listed('/sys/class/tpm')}")
            say(f"TPMFACT tpm0: {listed('/sys/class/tpm/tpm0')}")
            try:
                say("TPMFACT tpm_version_major: " + open("/sys/class/tpm/tpm0/tpm_version_major").read().strip())
            except OSError as error:
                say(f"TPMFACT tpm_version_major: none-{error.errno}")
            kernel = subprocess.run(["dmesg"], capture_output=True, text=True).stdout.splitlines()
            for line in [line for line in kernel if "tpm" in line.lower()][:20]:
                say("TPMFACT dmesg: " + line)

        # nodevice: Linux bound no driver to the TPM; unreadable: tpm0 without a sha256 bank, whose banks it lists.
        told = False
        def pcrs():
            global told
            try:
                return ",".join(open(f"/sys/class/tpm/tpm0/pcr-sha256/{index}").read().strip() for index in (0, 1, 7))
            except OSError as error:
                if not told:
                    told = True
                    tpm_facts()
                if not os.path.isdir("/sys/class/tpm/tpm0"):
                    return "nodevice"
                return f"unreadable-{error.errno}"

        def address():
            words = subprocess.run(
                ["ip", "-4", "-o", "addr", "show", "scope", "global"], capture_output=True, text=True).stdout.split()
            return words[words.index("inet") + 1] if "inet" in words else "none"

        sums, count, backwards, last, printed, checked = {}, 0, 0, 0, 0, 0
        while True:
            count += 1
            data = os.urandom(1 << 20)
            slot = count % 64
            descriptor = os.open(f"{folder}/{slot}", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            os.write(descriptor, data)
            os.fsync(descriptor)
            os.close(descriptor)
            sums[slot] = hashlib.sha256(data).hexdigest()
            for cpu in cpus:
                os.sched_setaffinity(0, {cpu})
                raw = time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
                backwards += raw < last
                last = raw
            os.sched_setaffinity(0, cpus)
            now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
            if now - checked >= 5_000_000_000:
                checked = now
                with open("/proc/sys/vm/drop_caches", "w") as caches:
                    caches.write("3")
                bad = [str(slot) for slot, digest in sorted(sums.items())
                       if hashlib.sha256(open(f"{folder}/{slot}", "rb").read()).hexdigest() != digest]
                say(f"VERIFY count={count} files={len(sums)} bad={','.join(bad) or 'none'} pcrs={pcrs()}")
            if now - printed >= 1_000_000_000:
                printed = now
                say(f"PROBE count={count} mono={now} backwards={backwards} boot={boot} address={address()}")
        PROBE
        """#
}

// What the engine's memory probe printed on the serial console.
enum MemoryProbe {
    struct Round: Hashable {
        var count: Int
        var boot: String
        var isWhole: Bool
    }

    static func rounds(in console: String) -> [Round] {
        console.matches(of: /MEMORY count=(\d+) boot=(\S+) (OK|BAD=\S+)/).compactMap {
            guard let count = Int($0.1) else { return nil }
            return Round(count: count, boot: String($0.2), isWhole: $0.3 == "OK")
        }
    }
}

// What the engine's writing probe printed on the serial console.
enum WritingProbe {
    struct Line: Hashable {
        var count: Int
        var monotonic: UInt64
        var backwards: Int
        var boot: String
        var address: String
    }

    struct Check: Hashable {
        var count: Int
        var files: Int
        var bad: String
        var pcrs: String
    }

    static func lines(in console: String) -> [Line] {
        console.matches(of: /PROBE count=(\d+) mono=(\d+) backwards=(\d+) boot=(\S+) address=(\S+)/).compactMap {
            guard let count = Int($0.1), let monotonic = UInt64($0.2), let backwards = Int($0.3) else { return nil }
            return Line(
                count: count, monotonic: monotonic, backwards: backwards, boot: String($0.4), address: String($0.5))
        }
    }

    // What the probe found of the TPM when its PCRs did not read.
    static func tpmFacts(in console: String) -> [String] {
        console.matches(of: /TPMFACT [^\r\n]*/).map { String($0.output) }
    }

    static func checks(in console: String) -> [Check] {
        console.matches(of: /VERIFY count=(\d+) files=(\d+) bad=(\S+) pcrs=(\S+)/).compactMap {
            guard let count = Int($0.1), let files = Int($0.2) else { return nil }
            return Check(count: count, files: files, bad: String($0.3), pcrs: String($0.4))
        }
    }
}

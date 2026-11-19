import Foundation
import OSMatesDomain
import Testing

// A library Linux machine runs a static x86_64 program through Rosetta once the person turns it on, from the
// start's first command and from a boot service on; a Mac without Rosetta is a Debug osmatesd's
// TestRosettaAvailability, as macOS 27 always has it (ADR-0134). Nothing x86_64 is downloaded: the program is the
// bytes below.
extension IntegrationTests.CloudImages {
    static let rosettaLine = "osmates-rosetta-ok"
    static let fixturePath = "/usr/local/bin/osmates-fixture"
    // What osmates-agent/src/rosetta.rs ships: Apple's magic, mask and flags, and where the share and the line go.
    static let rosettaMountPoint = "/run/osmates/rosetta"
    static let rosettaConf = "/run/binfmt.d/zz-osmates-rosetta.conf"
    static let rosettaRegisterLine =
        #":rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00"#
        + #":\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff"#
        + ":/run/osmates/rosetta/rosetta:PCF"

    // A static x86_64 ELF of 172 bytes: one PT_LOAD at 0x400000, write(1, line, 19), exit(0).
    static var x86Fixture: Data {
        let message = Array((rosettaLine + "\n").utf8)
        let code: [UInt8] = [
            0xB8, 0x01, 0x00, 0x00, 0x00,  // mov eax, 1 (write)
            0xBF, 0x01, 0x00, 0x00, 0x00,  // mov edi, 1
            0x48, 0x8D, 0x35, 0x10, 0x00, 0x00, 0x00,  // lea rsi, [rip + 16], the message after the code
            0xBA, UInt8(message.count), 0x00, 0x00, 0x00,  // mov edx, length
            0x0F, 0x05,  // syscall
            0xB8, 0x3C, 0x00, 0x00, 0x00,  // mov eax, 60 (exit)
            0x31, 0xFF,  // xor edi, edi
            0x0F, 0x05,  // syscall
        ]
        let base: UInt64 = 0x40_0000
        let headers = 64 + 56
        let size = UInt64(headers + code.count + message.count)
        var bytes: [UInt8] = [0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
        func append<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        append(UInt16(2))  // ET_EXEC
        append(UInt16(0x3E))  // EM_X86_64
        append(UInt32(1))
        append(base + UInt64(headers))  // e_entry
        append(UInt64(64))  // e_phoff
        append(UInt64(0))  // e_shoff
        append(UInt32(0))
        append(UInt16(64))  // e_ehsize
        append(UInt16(56))  // e_phentsize
        append(UInt16(1))  // e_phnum
        append(UInt16(64))  // e_shentsize
        append(UInt16(0))  // e_shnum
        append(UInt16(0))  // e_shstrndx
        append(UInt32(1))  // PT_LOAD
        append(UInt32(5))  // PF_R | PF_X
        append(UInt64(0))  // p_offset
        append(base)  // p_vaddr
        append(base)  // p_paddr
        append(size)  // p_filesz
        append(size)  // p_memsz
        append(UInt64(0x1000))  // p_align
        return Data(bytes + code + message)
    }

    // Copied in with `vm copy` and made executable, and a boot service in multi-user.target that runs it into a file
    // before the agent starts, so only the boot unit can have registered Rosetta by then.
    func installX86Fixture(in name: String, environment: IntegrationEnvironment) throws {
        let file = environment.workDirectory.appending(path: "osmates-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: environment.workDirectory, withIntermediateDirectories: true)
        try Self.x86Fixture.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try environment.run(environment.cli, "vm", "copy", file.path, "\(name):\(Self.fixturePath)")
        _ = try environment.guestOutput(name, "chmod", "0755", Self.fixturePath)
        let unit = """
            [Unit]
            Description=OSMates fixture at boot
            Before=osmates-agent.service

            [Service]
            Type=oneshot
            ExecStart=/bin/sh -c '\(Self.fixturePath) > /var/tmp/fixture-at-boot 2>&1'

            [Install]
            WantedBy=multi-user.target
            """
        _ = try environment.guestOutput(
            name, "/bin/sh", "-c",
            "printf '%s\\n' \"$1\" > /etc/systemd/system/fixture-at-boot.service && systemctl enable "
                + "fixture-at-boot.service", "sh", unit)
    }

    // `vm exec` runs it without a shell; nil when it printed its line.
    func x86FixtureFailure(in name: String, environment: IntegrationEnvironment) -> String? {
        do {
            let output = try environment.guestOutput(name, Self.fixturePath)
            return output == Self.rosettaLine ? nil : "it printed \(output)"
        } catch {
            return String(describing: error)
        }
    }

    func rosettaEntry(in name: String, environment: IntegrationEnvironment) -> String? {
        try? environment.guestOutput(name, "cat", "/proc/sys/fs/binfmt_misc/rosetta")
    }

    // The unit's state, result and exit status, and whether it ran in this boot.
    func rosettaUnitStatus(in name: String, environment: IntegrationEnvironment) throws -> String {
        let shown = try environment.guestOutput(
            name, "systemctl", "show", "-p", "ActiveState,Result,ExecMainStatus,ExecMainStartTimestampMonotonic",
            "osmates-rosetta.service")
        let fields = Dictionary(
            shown.split(separator: "\n").map { line in
                let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
                return (pair.first ?? "", pair.count > 1 ? pair[1] : "")
            }, uniquingKeysWith: { first, _ in first })
        let ran = (UInt64(fields["ExecMainStartTimestampMonotonic"] ?? "") ?? 0) > 0
        return [fields["ActiveState"], fields["Result"], fields["ExecMainStatus"]].map { $0 ?? "" }
            .joined(separator: " ") + (ran ? "" : " never ran")
    }

    @Test(.timeLimit(.minutes(40)))
    func runsAnX86ProgramThroughRosetta() async throws {
        let environment = try #require(environment)
        let name = "it-rosetta-\(UUID().uuidString.prefix(8).lowercased())"
        let daemon = IntegrationEnvironment.daemonLabel
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "16G",
            timeout: .seconds(2700))
        defer {
            environment.deleteDefault(daemon, "TestRosettaAvailability")
            environment.remove(name)
        }

        // (1) Off: no line, and the fixture is no program the kernel runs.
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try environment.info(of: name).rosetta?.on == false)
        #expect(try !environment.run(environment.cli, "vm", "info", name).contains("Rosetta"))
        try installX86Fixture(in: name, environment: environment)
        let off = x86FixtureFailure(in: name, environment: environment)
        #expect(off?.contains("Exec format error") == true, "\(off ?? "it ran without Rosetta")")
        let interfaces = try environment.guestOutput(name, "ls", "/sys/class/net")
        // ADR-0144 point 10: a Linux server has no sound device.
        let muted = environment.failure(["vm", "set", name, "--mute"])
        #expect(
            muted?.contains("This Linux machine has no sound device") == true, "\(muted ?? "it took mute")")
        #expect(try environment.info(of: name).sound == nil)

        // (2) It adds a device, so a running machine refuses it.
        let running = environment.failure(["vm", "set", name, "--rosetta"])
        #expect(running?.contains("only while it is shut down") == true, "\(running ?? "a running machine took it")")
        try await environment.stopsAndWaits(name)

        // (3) On: the first command after the start runs it, with no wait for any event, and so did a boot service.
        let set = try environment.run(environment.cli, "vm", "set", name, "--rosetta")
        #expect(set.contains("Rosetta: on, for x86_64 Linux programs from the machine's next start."), "\(set)")
        var mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(x86FixtureFailure(in: name, environment: environment) == nil)
        #expect(
            try environment.event("the guest runs x86_64 Linux programs through Rosetta", of: name, after: mark) != nil)
        #expect(
            try environment.run(environment.cli, "vm", "info", name).contains(
                "Rosetta: on; the guest runs x86_64 Linux programs through it."))
        let status = try #require(try environment.info(of: name).rosetta)
        #expect(status.on && status.inThisRun == true && status.guest == .registered(byGuest: false))
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.guestOutput(name, "cat", "/var/tmp/fixture-at-boot")) == Self.rosettaLine
            }, "a boot service ran it")
        let entry = try #require(rosettaEntry(in: name, environment: environment))
        #expect(entry.hasPrefix("enabled\n") && entry.contains("interpreter /run/osmates/rosetta/rosetta\n"))
        #expect(entry.contains("flags: POCF\n"), "\(entry)")
        #expect(try environment.guestOutput(name, "cat", Self.rosettaConf) == Self.rosettaRegisterLine)
        let mount = try environment.guestOutput(name, "findmnt", "-no", "FSTYPE,OPTIONS", Self.rosettaMountPoint)
        #expect(mount.hasPrefix("virtiofs ro,"), "\(mount)")
        #expect(try rosettaUnitStatus(in: name, environment: environment) == "active success 0")
        #expect(try environment.guestOutput(name, "ls", "/sys/class/net") == interfaces, "the network keeps its name")
        print("Rosetta boot unit: \(try environment.guestOutput(name, "systemd-analyze", "blame", "--no-pager"))")

        // (4) systemd-binfmt drops every entry when it runs, and registers ours again from /run/binfmt.d.
        _ = try environment.guestOutput(name, "systemctl", "restart", "systemd-binfmt")
        #expect(rosettaEntry(in: name, environment: environment)?.hasPrefix("enabled\n") == true)
        #expect(x86FixtureFailure(in: name, environment: environment) == nil)

        // (5) A resume has the share its memory was saved with; the framework may refuse to save it, which the probe
        // "does the framework save a machine with the share" answers first (ADR-0134).
        mark = try environment.lastEvent(of: name)
        let suspended = environment.failure(["vm", "suspend", name])
        let saves = suspended == nil
        if saves {
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.event("resumed from memory saved", of: name, after: mark) != nil)
            #expect(x86FixtureFailure(in: name, environment: environment) == nil, "right after the resume")
        } else {
            print("Rosetta suspend refused: \(suspended ?? "")")
            #expect(suspended?.contains("cannot be suspended") == true, "\(suspended ?? "")")
        }

        // (6) A Mac without Rosetta for Linux.
        try environment.writeDefault(daemon, "TestRosettaAvailability", "notInstalled")
        if saves {
            try environment.run(environment.cli, "vm", "suspend", name)
            let refused = environment.failure(["vm", "start", name])
            #expect(refused?.contains("saved memory has Rosetta") == true, "\(refused ?? "it resumed")")
            let line = "osmates vm stop \(name) --discard && osmates vm start \(name)"
            #expect(refused?.contains(line) == true, "\(refused ?? "")")
            let suspendedInfo = try environment.info(of: name)
            #expect(suspendedInfo.status.state == .suspended && suspendedInfo.rosetta?.saved == true)
            let resume = try environment.run(environment.cli, "vm", "info", name)
            #expect(
                resume.contains(
                    "Rosetta: on; the saved memory has it, but Rosetta for Linux isn't installed on this Mac, so the "
                        + "machine starts only from its disk."), "\(resume)")
            try environment.run(environment.cli, "vm", "stop", name, "--discard")
        } else {
            try await environment.stopsAndWaits(name)
        }
        mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let reason = "Rosetta for Linux isn't installed on this Mac"
        #expect(try environment.info(of: name).status.detail?.contains(reason) == true)
        #expect(try environment.event("started without Rosetta", of: name, after: mark) != nil)
        #expect(try environment.events(of: name, after: mark).contains { $0.contains(reason) })
        let none = try environment.run(environment.cli, "vm", "info", name)
        #expect(none.contains("Rosetta: on, but this run has none: Rosetta for Linux isn't installed"), "\(none)")
        #expect(rosettaEntry(in: name, environment: environment) == nil)
        #expect(environment.failure(["vm", "exec", name, "--", "findmnt", Self.rosettaMountPoint]) != nil)
        #expect(
            try rosettaUnitStatus(in: name, environment: environment) == "active success 0", "no share is no failure")
        #expect(x86FixtureFailure(in: name, environment: environment) != nil)

        // (7) Installed, as after softwareupdate: the next start has it.
        environment.deleteDefault(daemon, "TestRosettaAvailability")
        try await environment.stopsAndWaits(name)
        mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(
            try environment.event("the guest runs x86_64 Linux programs through Rosetta", of: name, after: mark) != nil)
        #expect(x86FixtureFailure(in: name, environment: environment) == nil)

        // (8) Off again: nothing of it stays in the guest.
        try await environment.stopsAndWaits(name)
        try environment.run(environment.cli, "vm", "set", name, "--no-rosetta")
        mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try !environment.events(of: name, after: mark).contains { $0.contains("Rosetta") })
        #expect(try !environment.run(environment.cli, "vm", "info", name).contains("Rosetta"))
        #expect(rosettaEntry(in: name, environment: environment) == nil)
        let offAgain = x86FixtureFailure(in: name, environment: environment)
        #expect(offAgain?.contains("Exec format error") == true, "\(offAgain ?? "it ran without Rosetta")")
        try await environment.stopsAndWaits(name)
    }

    // SELinux enforcing, and a container: podman, an arm64 package, builds an image of the fixture alone for
    // linux/amd64, whose process runs as container_t with the runtime outside the container's mounts.
    @Test(.timeLimit(.minutes(40)))
    func runsTheFixtureOnFedoraWithSELinux() async throws {
        let environment = try #require(environment)
        let name = "it-rosetta-fedora-\(UUID().uuidString.prefix(8).lowercased())"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "fedora-44", "--memory", "2G", "--disk", "16G",
            timeout: .seconds(2700))
        defer { environment.remove(name) }
        try environment.run(environment.cli, "vm", "set", name, "--rosetta")
        let mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

        #expect(try environment.guestOutput(name, "getenforce") == "Enforcing")
        #expect(
            try environment.event("the guest runs x86_64 Linux programs through Rosetta", of: name, after: mark) != nil)
        try installX86Fixture(in: name, environment: environment)
        #expect(x86FixtureFailure(in: name, environment: environment) == nil)

        // The build's own output is kept: the container's run alone prints the line the check reads.
        let build = """
            set -e
            command -v podman > /dev/null || dnf install -y podman 2>&1
            dir=$(mktemp -d)
            cp \(Self.fixturePath) "$dir/fixture"
            printf 'FROM scratch\\nCOPY fixture /fixture\\nENTRYPOINT ["/fixture"]\\n' > "$dir/Containerfile"
            podman build --platform linux/amd64 -t localhost/osmates-fixture "$dir" 2>&1
            """
        let built = try IntegrationEnvironment.finished(
            environment.cli, ["vm", "exec", name, "--", "/bin/sh", "-c", build], timeout: .seconds(900))
        Attachment.record(built.output + built.errors, named: "\(name)-podman-build.txt")
        try #require(
            built.worked,
            "podman's build: exit \(built.status), \(built.output.suffix(3000)) \(built.errors.suffix(2000))")
        let ran = try IntegrationEnvironment.finished(
            environment.cli,
            [
                "vm", "exec", name, "--", "podman", "run", "--rm", "--platform", "linux/amd64",
                "localhost/osmates-fixture",
            ],
            timeout: .seconds(300))
        let containerRan = ran.worked && ran.output.trimmingCharacters(in: .whitespacesAndNewlines) == Self.rosettaLine
        #expect(containerRan, "podman run: exit \(ran.status), \(ran.output) \(ran.errors)")
        if !containerRan {
            // SELinux on the virtiofs Rosetta runtime or not: the denials, the runtime's label, the binfmt entry, and
            // the same run once without labels.
            let selinux = """
                ausearch -m AVC,USER_AVC,SELINUX_ERR -ts recent 2>&1 || journalctl -k -b --no-pager -g avc 2>&1
                echo; dmesg | tail -n 20
                echo; ls -lZ /run/osmates/rosetta/rosetta 2>&1
                echo; cat /proc/sys/fs/binfmt_misc/rosetta 2>&1
                echo; podman run --rm --platform linux/amd64 --security-opt label=disable localhost/osmates-fixture 2>&1
                echo "label=disable exit $?"
                """
            let kept = try? IntegrationEnvironment.finished(
                environment.cli, ["vm", "exec", name, "--", "/bin/sh", "-c", selinux], timeout: .seconds(300))
            Attachment.record(
                kept.map { "exit \($0.status)\n\($0.output)\n\($0.errors)" } ?? "the probe did not run",
                named: "\(name)-selinux.txt")
        }
        try await environment.stopsAndWaits(name)
    }
}

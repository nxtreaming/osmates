import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

struct IntegrationEnvironment: Sendable {
    static let current: IntegrationEnvironment? = {
        guard let app = setting("OSMATES_APP"), let guest = setting("OSMATES_TEST_GUEST") else { return nil }
        return IntegrationEnvironment(app: URL(filePath: app), guest: URL(filePath: guest))
    }()

    // An empty value counts as unset, as Make passes a variable nobody gave.
    static func setting(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
    }

    // The checkout the tests were built from.
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let isAvailable = current != nil

    let app: URL
    let guest: URL

    var cli: URL { app.appending(path: "Contents/Helpers/osmates") }
    var appExecutable: URL { app.appending(path: "Contents/MacOS/OSMates") }
    var workDirectory: URL {
        guest.deletingLastPathComponent().deletingLastPathComponent().appending(path: "integration")
    }

    static let daemonLabel = "com.osmates.OSMates.Daemon"

    // The agents of another protocol that `make agent-variant` builds, which the app has to replace (ADR-0040).
    static let agentVariants = setting("OSMATES_AGENT_VARIANT").map { URL(filePath: $0) }

    // The Windows architecture probes `make .cache/arch-probes/arch-probe-arm64x.exe` builds (ADR-0041).
    static let archProbes = setting("OSMATES_ARCH_PROBES").map { URL(filePath: $0) }

    // The graphics step's probes and scripts, which `make integration` builds, and Microsoft's WebView2 SDK, which it
    // fetches (ADR-0114).
    static let graphicsProbes = setting("OSMATES_GRAPHICS_PROBES").map {
        URL(filePath: $0, directoryHint: .isDirectory)
    }
    static let webView2SDK = setting("OSMATES_WEBVIEW2_SDK").map { URL(filePath: $0, directoryHint: .isDirectory) }

    // fio's Windows installer, which `make integration` downloads and checks (ADR-0046).
    static let fioInstaller = setting("OSMATES_FIO_MSI").map { URL(filePath: $0) }
    // Debian trixie's release build of EDK2, which the Windows suite's firmware-update step puts in a machine first:
    // its code.fd and version.txt, which `make integration` fetches (ADR-0172).
    static let otherFirmware = setting("OSMATES_EDK2_OTHER").map { URL(filePath: $0, directoryHint: .isDirectory) }
    // alsa-utils and its libraries for Ubuntu on the engine, which `make integration` fetches (ADR-0099).
    static let alsaPackages = setting("OSMATES_ALSA_DEBS").map { URL(filePath: $0, directoryHint: .isDirectory) }

    // The state probe, which `make integration` builds and signs (ADR-0064).
    static let stateProbe = setting("OSMATES_STATE_PROBE").map { URL(filePath: $0) }

    // The publisher a signed Windows agent has; unset, the Windows suite expects an unsigned one (ADR-0089).
    static let windowsAgentPublisher = setting("OSMATES_WINDOWS_AGENT_PUBLISHER")

    // The test runner starts `osmates mcp`, so it is the agent's client. It is signed ad hoc, by a code that changes with
    // Xcode, so every run allows it again, for 24 hours (ADR-0077).
    static var runner: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    func allowAgents(
        on machine: String, scopes: [AgentScope] = AgentScope.allCases, folders: [URL] = [], client: String = runner
    ) throws {
        try Self.run(
            cli,
            [
                "agents", "allow", client, "--vm", machine, "--scope", scopes.map(\.rawValue).joined(separator: ","),
                "--for", "24h",
            ] + folders.flatMap { ["--folder", $0.path] })
    }

    func allowAgentsToMakeMachines(client: String = runner) throws {
        try Self.run(cli, ["agents", "allow", client, "--new-machines", "--for", "24h"])
    }
}

// What fio's JSON output says of a job's reads (fio's HOWTO, "JSON output").
struct FioReport: Decodable {
    struct Job: Decodable {
        var read: Direction
    }

    struct Direction: Decodable {
        var bandwidth: Double
        var iops: Double

        enum CodingKeys: String, CodingKey {
            case bandwidth = "bw_bytes"
            case iops
        }
    }

    var jobs: [Job]
}

// A small volume on a disk image, APFS unless asked otherwise, which a test can fill without touching the host's own
// volume.
struct ImageVolume {
    let image: URL
    let mountPoint: URL

    static func attach(size: String, named name: String, at image: URL, fileSystem: String = "APFS") throws
        -> ImageVolume
    {
        let diskutil = URL(filePath: "/usr/sbin/diskutil")
        try FileManager.default.createDirectory(
            at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try IntegrationEnvironment.run(
            diskutil,
            ["image", "create", "blank", "--fs", fileSystem, "--size", size, "--volumeName", name, image.path])
        let attached = try IntegrationEnvironment.run(diskutil, ["image", "attach", image.path])
        guard let line = attached.split(separator: "\n").last(where: { $0.contains("/Volumes/") }),
            let start = line.range(of: "/Volumes/")
        else { throw CommandFailure(command: "diskutil image attach", output: attached) }
        let mountPoint = String(line[start.lowerBound...]).trimmingCharacters(in: .whitespaces)
        return ImageVolume(image: image, mountPoint: URL(filePath: mountPoint))
    }

    // `diskutil image` has no detach verb.
    func eject() {
        _ = try? IntegrationEnvironment.run(URL(filePath: "/usr/sbin/diskutil"), ["eject", mountPoint.path])
        try? FileManager.default.removeItem(at: image)
    }

    var freeSpace: Int {
        var status = statfs()
        guard statfs(mountPoint.path, &status) == 0 else { return 0 }
        return Int(status.f_bavail) * Int(status.f_bsize)
    }

    // A file of `count` bytes that take room on the volume: written, not sparse.
    func fill(_ name: String, bytes count: Int) throws -> URL {
        let url = mountPoint.appending(path: name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let chunk = Data(repeating: 0xA5, count: 1 << 20)
        var left = count
        while left > 0 {
            try handle.write(contentsOf: chunk.prefix(left))
            left -= min(left, chunk.count)
        }
        try handle.synchronize()
        return url
    }
}

extension IntegrationEnvironment {
    // What a file's blocks take on its volume, as `du` and `vm info` count them.
    static func allocatedBytes(of url: URL) throws -> UInt64 {
        var status = stat()
        guard stat(url.path, &status) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        return UInt64(max(status.st_blocks, 0)) * 512
    }

    // The parts of `ranges` that hold data in the file rather than a hole.
    static func dataRanges(of url: URL, in ranges: [Range<UInt64>]) throws -> [Range<UInt64>] {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        var found: [Range<UInt64>] = []
        for range in ranges {
            let end = off_t(range.upperBound)
            var position = off_t(range.lowerBound)
            while position < end {
                let data = lseek(descriptor, position, SEEK_DATA)
                // ENXIO: only a hole from `position` to the end of the file.
                if data < 0, errno == ENXIO { break }
                guard data >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard data < end else { break }
                let hole = lseek(descriptor, data, SEEK_HOLE)
                guard hole > data else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                position = min(hole, end)
                found.append(UInt64(data)..<UInt64(position))
            }
        }
        return found
    }

    func guestAgent(for system: GuestOperatingSystem) throws -> GuestAgentManifest.Entry {
        let url = app.appending(path: "Contents/Resources/\(GuestAgentManifest.fileName)")
        let manifest = try JSONDecoder().decode(GuestAgentManifest.self, from: Data(contentsOf: url))
        return try #require(manifest.agents.first { $0.system == system })
    }

    // How events and `vm info` name an agent: its version and the start of its build.
    func appAgent(for system: GuestOperatingSystem) throws -> String {
        let agent = try guestAgent(for: system)
        return "\(agent.version) (\(agent.agentSHA256.short))"
    }

    // The variant's version is the app's; its build is its SHA-256.
    func variant(_ file: URL, for system: GuestOperatingSystem) throws -> String {
        let digest = try run(URL(filePath: "/usr/bin/shasum"), "-a", "256", file.path)
        return "\(try guestAgent(for: system).version) (\(digest.prefix(8)))"
    }

    func events(of machine: String) throws -> [String] {
        try run(cli, "vm", "events", machine).components(separatedBy: .newlines)
    }

    // By its identifier, as a test's name may be another run's too.
    func events(of spec: VirtualMachineSpec) throws -> [String] {
        try events(of: spec.id.description)
    }

    // The sequence number of the machine's last event, which `vm events` prints first, as `#12`.
    func lastEvent(of machine: String) throws -> UInt64 {
        try events(of: machine).compactMap(Self.sequence).max() ?? 0
    }

    func lastEvent(of spec: VirtualMachineSpec) throws -> UInt64 {
        try events(of: spec).compactMap(Self.sequence).max() ?? 0
    }

    // The sequence number of the first event after `sequence` that contains `text`.
    func event(_ text: String, of machine: String, after sequence: UInt64) throws -> UInt64? {
        Self.event(text, in: try events(of: machine), after: sequence)
    }

    func event(_ text: String, of spec: VirtualMachineSpec, after sequence: UInt64) throws -> UInt64? {
        Self.event(text, in: try events(of: spec), after: sequence)
    }

    private static func event(_ text: String, in events: [String], after sequence: UInt64) -> UInt64? {
        events.first { (Self.sequence(of: $0) ?? 0) > sequence && $0.contains(text) }.flatMap(Self.sequence)
    }

    private static func sequence(of event: String) -> UInt64? {
        UInt64(event.dropFirst().prefix(while: \.isNumber))
    }

    func events(of machine: String, after sequence: UInt64) throws -> [String] {
        try events(of: machine).filter { (Self.sequence(of: $0) ?? 0) > sequence }
    }

    // The machine's events after event `sequence` show an update from `from` to `to`, and then `to` connected.
    func showsUpdate(of machine: String, from: String, to: String, after sequence: UInt64 = 0) throws -> Bool {
        let events = try events(of: machine, after: sequence)
        guard let updating = events.lastIndex(where: { $0.contains("updating the guest agent from \(from) to \(to)") })
        else { return false }
        return events[updating...].contains { $0.contains("guest agent \(to) connected") }
    }

    // The lines of the machine's worker log from `date` on, which the log dates in whole seconds.
    func workerLog(of machine: String, since date: Date) throws -> [Substring] {
        let start = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        return try run(cli, "vm", "logs", machine, "--source", "worker").split(separator: "\n").filter { line in
            (try? Date(String(line.prefix { $0 != " " }), strategy: .iso8601)).map { $0 >= start } == true
        }
    }

    // The lines that name the machine from every worker since `date`, in whole seconds, also from workers that have
    // exited, as a suspend's or a revert's: `vm logs` reads only the running worker's own (ProcessLog).
    func workersLog(of machine: String, since date: Date) throws -> [Substring] {
        try run(
            URL(filePath: "/usr/bin/log"), "show", "--start", "@\(Int(date.timeIntervalSince1970.rounded(.down)))",
            "--style", "compact", "--predicate",
            "subsystem == \"com.osmates.OSMates\" AND process == \"OSMatesWorker\" AND eventMessage CONTAINS \"\(machine)\""
        ).split(separator: "\n")
    }

    // The snapshot holds the machine's worker logged, in seconds (ADR-0053).
    func holds(of machine: String) throws -> [Double] {
        try run(cli, "vm", "logs", machine, "--source", "worker").split(whereSeparator: \.isNewline).compactMap {
            line in
            line.firstMatch(of: /The snapshot held (\S+) for ([0-9.]+) s/).flatMap {
                $0.output.1 == machine ? Double($0.output.2) : nil
            }
        }
    }
}

extension IntegrationEnvironment {
    func makeMachine(
        named name: String,
        network: NetworkAttachment? = nil,
        display: DisplaySpec? = nil,
        kernelOptions: String = ""
    ) throws -> (url: URL, spec: VirtualMachineSpec) {
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        // The worker empties the log a moment after `vm start` returns; an earlier run's must not be read meanwhile.
        let log = workDirectory.appending(path: "\(name).console.log")
        try? FileManager.default.removeItem(at: log)
        let spec = VirtualMachineSpec(
            name: name,
            cpuCount: 1,
            memorySize: 512 << 20,
            boot: .linuxKernel(
                LinuxKernelBoot(
                    kernel: guest.appending(path: "Image"),
                    initialRamdisk: guest.appending(path: "initramfs.cpio.gz"),
                    commandLine: "console=hvc0 \(kernelOptions)"
                )
            ),
            network: network,
            display: display,
            serialConsoleLog: log
        )
        let url = workDirectory.appending(path: "\(name).json")
        try JSONEncoder().encode(spec).write(to: url)
        return (url, spec)
    }

    func start(_ machine: (url: URL, spec: VirtualMachineSpec)) throws {
        try run(cli, "vm", "start", machine.url.path)
    }

    func listing() throws -> LibraryListing {
        let decoder = PublishedJSON.decoder()
        return try decoder.decode(LibraryListing.self, from: Data(run(cli, "vm", "list", "--json").utf8))
    }

    func virtualMachines() throws -> [VirtualMachineStatus] {
        try listing().machines.map(\.status)
    }

    func status(of spec: VirtualMachineSpec) throws -> VirtualMachineStatus? {
        try virtualMachines().first { $0.id == spec.id }
    }

    func console(of spec: VirtualMachineSpec) -> String {
        guard let url = spec.serialConsoleLog, let log = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return log.replacingOccurrences(of: "\r\n", with: "\n")
    }

    func waitForConsole(_ spec: VirtualMachineSpec, containing marker: String, timeout: Duration = .seconds(45))
        async throws -> String?
    {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let url = spec.serialConsoleLog, let log = try? String(contentsOf: url, encoding: .utf8),
                let line = log.components(separatedBy: .newlines).last(where: { $0.contains(marker) })
            {
                return line
            }
            try await Task.sleep(for: .seconds(1))
        }
        return nil
    }

    func guestAddress(of spec: VirtualMachineSpec) async throws -> String? {
        try await address(after: "OSMATES-TEST-GUEST ready address=", in: spec)
    }

    func renewedAddress(of spec: VirtualMachineSpec) async throws -> String? {
        try await address(after: "OSMATES-TEST-GUEST renewed address=", in: spec)
    }

    private func address(after marker: String, in spec: VirtualMachineSpec) async throws -> String? {
        let line = try await waitForConsole(spec, containing: marker)
        guard let address = line?.split(separator: "=").last.map(String.init), address != "none" else { return nil }
        return address
    }

    // curl, not URLSession: Local Network privacy blocks the test process from reaching guest addresses.
    func httpReply(from address: String) async -> String? {
        let reply = try? run(URL(filePath: "/usr/bin/curl"), "--silent", "--max-time", "5", "http://\(address):8080/")
        let text = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    func ssh(_ address: String, user: String, key: URL, _ command: String) throws -> String {
        try run(
            URL(filePath: "/usr/bin/ssh"), "-i", key.path, "-o", "StrictHostKeyChecking=no", "-o",
            "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=5", "-o", "BatchMode=yes",
            "\(user)@\(address)", command
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // `osmates ssh <machine> -- <command>`, with no input, the way a person runs it (ADR-0056).
    func osmatesSSH(_ machine: String, user: String? = nil, renewingHostKey: Bool = false, _ command: String) throws
        -> String
    {
        try osmatesSSHWithErrors(machine, user: user, renewingHostKey: renewingHostKey, command).output
    }

    // The same over the dial, as ADR-0056's checks of the address, the firewall and Local Network need: ssh-proxy
    // goes through the guest agent when the dial fails, and says so on standard error (ADR-0084).
    func osmatesSSHDirectly(
        _ machine: String, user: String? = nil, renewingHostKey: Bool = false, _ command: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String {
        let (output, errors) = try osmatesSSHWithErrors(machine, user: user, renewingHostKey: renewingHostKey, command)
        #expect(!errors.contains("through its guest agent"), "\(errors)", sourceLocation: sourceLocation)
        return output
    }

    func osmatesSSHWithErrors(_ machine: String, user: String?, renewingHostKey: Bool, _ command: String) throws
        -> (output: String, errors: String)
    {
        let options = (user.map { ["--user", $0] } ?? []) + (renewingHostKey ? ["--renew-host-key"] : [])
        // A guest that reverts or restarts under the session never closes it: keepalives end it within 15 seconds.
        let arguments =
            ["ssh", machine] + options + [
                "--", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-n",
                command,
            ]
        let ended = try Self.finished(cli, arguments)
        guard ended.worked else {
            throw CommandFailure(
                command: (["osmates"] + arguments).joined(separator: " "),
                output: ended.timedOut ? "did not end in \(Self.commandTimeout)" : ended.errors + ended.output,
                status: ended.status)
        }
        return (ended.output.trimmingCharacters(in: .whitespacesAndNewlines), ended.errors)
    }

    // ssh with no key to offer fails and names the ways the guest's sshd takes; a password must be none of them.
    func checkSSHRefusesPasswords(_ machine: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let ended = try Self.finished(
            cli, ["ssh", machine, "--", "-o", "BatchMode=yes", "-o", "PubkeyAuthentication=no", "-n", "true"])
        let denied = try #require(
            ended.errors.firstMatch(of: /Permission denied \(([^)]*)\)/), "\(ended.errors)",
            sourceLocation: sourceLocation)
        let methods = denied.1.split(separator: ",")
        #expect(
            methods.contains("publickey") && !methods.contains("password") && !methods.contains("keyboard-interactive"),
            "\(methods)", sourceLocation: sourceLocation)
    }

    // ssh as the person runs it once the Include is in, from a configuration of the line install writes, with its `~`
    // and quotes, so that ~/.ssh is left alone.
    // Over the dial too: ssh prints what ssh-proxy says on standard error, which names the guest agent (ADR-0084).
    func sshThroughInclude(
        _ host: String, _ command: String, options: [String] = [], sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> String {
        let configuration = workDirectory.appending(path: "ssh-include-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let editor = SSHConfigEditor(
            home: FileManager.default.homeDirectoryForCurrentUser, includedFile: SSHConfigEditor.defaultIncludedFile)
        try "\(editor.includeLine)\n".write(to: configuration, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: configuration) }
        let arguments = ["-F", configuration.path, "-o", "BatchMode=yes", "-n"] + options + [host, command]
        let ended = try Self.finished(URL(filePath: "/usr/bin/ssh"), arguments)
        guard ended.worked else {
            throw CommandFailure(
                command: (["ssh"] + arguments).joined(separator: " "),
                output: ended.timedOut ? "did not end in \(Self.commandTimeout)" : ended.errors + ended.output,
                status: ended.status)
        }
        #expect(!ended.errors.contains("through its guest agent"), "\(ended.errors)", sourceLocation: sourceLocation)
        return ended.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func exec(_ machine: String, _ arguments: [String], options: [String] = []) throws -> GuestCommandResult {
        let output = try Self.run(cli, ["vm", "exec", machine, "--json"] + options + ["--"] + arguments)
        return try JSONDecoder().decode(GuestCommandResult.self, from: Data(output.utf8))
    }

    // The job's id.
    func detach(_ machine: String, _ arguments: [String], options: [String] = []) throws -> String {
        let started = try Self.run(cli, ["vm", "exec", "--detach", machine] + options + ["--"] + arguments)
        return try #require(started.firstMatch(of: /job-[0-9a-f]+/).map { String($0.output) }, "\(started)")
    }

    // nil when the command succeeds.
    func failure(_ arguments: [String]) -> String? {
        do {
            try Self.run(cli, arguments)
            return nil
        } catch let failure as CommandFailure {
            return failure.output
        } catch {
            return String(describing: error)
        }
    }

    // A macOS guest runs a program on the desktop of the user at the screen, through its session helper, and says it
    // cannot choose the architecture (ADR-0041).
    func expectsDesktopNotArchitecture(
        in machine: String, user: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        #expect(
            try guestOutput(machine, options: ["--desktop"], "/usr/bin/id", "-un") == user,
            sourceLocation: sourceLocation)
        let failure = failure(["vm", "exec", machine, "--arch", "x64", "--", "/usr/bin/true"])
        #expect(
            failure?.contains("The guest cannot do that") == true, "--arch x64: \(failure ?? "it ran")",
            sourceLocation: sourceLocation)
    }

    func guestOutput(_ machine: String, options: [String] = [], _ arguments: String...) throws -> String {
        try guestOutput(machine, options: options, arguments)
    }

    func guestOutput(_ machine: String, options: [String] = [], _ arguments: [String]) throws -> String {
        let result = try exec(machine, arguments, options: options)
        guard result.exitCode == 0 else {
            throw CommandFailure(
                command: arguments.joined(separator: " "),
                output: "exit \(result.exitCode.map(String.init) ?? "-"), "
                    + String(decoding: result.standardError, as: UTF8.self))
        }
        return String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // A console cursor blinks every 200 ms, so its display is never still (ADR-0071 point 5). The stall and lockup
    // warnings a busy Mac brings would change it too: the lockup detectors are off (their warnings are emergencies),
    // and other messages stay off the console. A panic still shows.
    func stillsTheConsole(of machine: String) throws {
        _ = try guestOutput(
            machine, "/bin/sh", "-c",
            "echo 0 > /sys/class/graphics/fbcon/cursor_blink && echo 0 > /proc/sys/kernel/watchdog && dmesg -n 1")
    }

    // The lines on a machine's screen, as `osmates vm text` reads them.
    func screenLines(of machine: String) throws -> [ScreenText] {
        try JSONDecoder().decode([ScreenText].self, from: Data(run(cli, "vm", "text", machine, "--json").utf8))
    }

    func screenText(of machine: String) throws -> String {
        try screenLines(of: machine).map(\.text).joined(separator: "\n")
    }

    // 1 GiB of random data in a file, and its SHA-256.
    func makeGibibyte(named name: String) throws -> (url: URL, sha256: String) {
        let url = workDirectory.appending(path: name)
        let shell = URL(filePath: "/bin/sh")
        try Self.run(shell, ["-c", "head -c 1073741824 /dev/urandom > \"$1\"", "sh", url.path])
        return (url, try Self.run(shell, ["-c", "shasum -a 256 < \"$1\"", "sh", url.path]))
    }

    // The SHA-256 of what a program in the guest writes back of a file fed to its input. A shell pipeline carries the
    // data, which never passes through the test's own memory.
    func sha256(of file: URL, echoedBy program: [String], in machine: String) throws -> String {
        let script =
            "cli=$1 machine=$2 file=$3; shift 3; \"$cli\" vm exec -i \"$machine\" -- \"$@\" < \"$file\" | shasum -a 256"
        return try Self.run(
            URL(filePath: "/bin/sh"), ["-c", script, "sh", cli.path, machine, file.path] + program)
    }

    func makeSSHKey(named name: String) throws -> URL {
        let key = workDirectory.appending(path: name)
        try? FileManager.default.removeItem(at: key)
        try? FileManager.default.removeItem(at: key.appendingPathExtension("pub"))
        try run(URL(filePath: "/usr/bin/ssh-keygen"), "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key.path)
        return key
    }

    func stop(_ spec: VirtualMachineSpec) {
        powerOff(spec.id, named: spec.name)
    }

    func stop(named name: String) {
        do {
            guard let machine = try virtualMachines().first(where: { $0.name == name }) else { return }
            powerOff(machine.id, named: name)
        } catch {
            Issue.record("\(name) was not stopped: the machines could not be listed: \(error)")
        }
    }

    // A forced stop turns the machine off at once and ends it stopped, also when its worker does not answer (ADR-0060),
    // so a teardown that ends otherwise, or leaves the worker running, fails the test. A machine the test ended is
    // left as it is, but for a worker that outlived it. False once the machine is no longer listed, as an ephemeral one
    // osmatesd deleted when it ended.
    @discardableResult
    private func powerOff(_ id: VirtualMachineID, named name: String) -> Bool {
        func state() throws -> VirtualMachineState? {
            try virtualMachines().first { $0.id == id }?.state
        }
        var current: VirtualMachineState?
        do {
            current = try state()
        } catch {
            Issue.record("\(name) was not stopped: the machines could not be listed: \(error)")
            killWorkers(of: id)
            return true
        }
        guard let listed = current, !listed.isFinal else {
            killWorkers(of: id)
            return current != nil
        }
        var asked = false
        let deadline = ContinuousClock.now + Self.powerOffBound
        while let seen = current, !seen.isFinal, ContinuousClock.now < deadline {
            // A machine whose worker has not checked in yet answers that it is not ready.
            if !asked {
                asked = (try? run(cli, "vm", "stop", id.description, "--force")) != nil
            }
            Thread.sleep(forTimeInterval: 0.25)
            if case .success(let read) = Result(catching: state) {
                current = read
            }
        }
        if let current, current != .stopped {
            Issue.record("\(name)'s forced stop left it \(current.rawValue)")
        }
        let exited = ContinuousClock.now + Self.workerExitBound
        while !workers(of: id).isEmpty, ContinuousClock.now < exited {
            Thread.sleep(forTimeInterval: 0.25)
        }
        let left = workers(of: id)
        if !left.isEmpty {
            killWorkers(of: id)
            Issue.record("\(name)'s worker \(left) still ran after its forced stop and was killed")
        }
        return current != nil
    }

    private func killWorkers(of id: VirtualMachineID) {
        if !workers(of: id).isEmpty {
            _ = try? run(URL(filePath: "/usr/bin/pkill"), "-f", "OSMatesWorker --machine \(id)")
        }
    }

    // osmatesd gives a worker 5 seconds to turn its machine off and a force-quit one 15 seconds to exit (ADR-0060), and
    // a worker exits within 10 seconds of a stop (ADR-0063); a revert stops and starts a machine in seconds. The rest is
    // room for a loaded host.
    static let powerOffBound = Duration.seconds(60)
    static let workerExitBound = Duration.seconds(30)
    static let deleteBound = Duration.seconds(120)

    // Now, or at the test's end with OSMATES_KEEP_FAILED_MACHINES=1, which keeps it when the test failed.
    func remove(_ name: String) {
        if let machines = KeepsFailedMachinesTrait.current {
            machines.removeAtEnd(name)
        } else {
            delete(name)
        }
    }

    // A caller next starts a guest or changes the stopped machine, so a machine that does not stop ends the test.
    func stopsAndWaits(_ name: String) async throws {
        try run(cli, "vm", "stop", name)
        try #require(
            try await eventually(timeout: .seconds(120)) {
                try virtualMachines().first { $0.name == name }?.state == .stopped
            }, "\(name) did not stop")
    }

    // A machine the person paused gets no flush, which its guest cannot answer (ADR-0048). The snapshot still waits in
    // the hold for its copies' split, which grows with the disk's pieces (ADR-0053), so the bound leaves the hold out.
    func takesAPausedSnapshot(of name: String, named snapshot: String) throws {
        let logged = try holds(of: name).count
        let started = ContinuousClock.now
        try run(cli, "snapshot", "create", name, "--name", snapshot)
        let took = (ContinuousClock.now - started) / .seconds(1)
        let held = Array(try holds(of: name).dropFirst(logged))
        let outside = took - held.reduce(0, +)
        #expect(held.count == 1, "the worker logged holds of \(held) s for the snapshot")
        #expect(outside < 10, "no wait for a flush the guest cannot answer: \(took) s, \(held) s of it held")
        print("The paused machine's snapshot took \(String(format: "%.1f", took)) s, held \(held) s.")
    }

    // A creation is deleted without a stop, which would count as its installation's end (ADR-0063).
    func delete(_ name: String) {
        if let creation = try? listing().creations.first(where: { $0.name == name }) {
            _ = try? run(cli, "vm", "delete", name)
            let left = workers(of: creation.id)
            if !left.isEmpty {
                Issue.record("\(name)'s worker \(left) still ran when `vm delete` returned")
            }
            return
        }
        let machines: [VirtualMachineStatus]
        do {
            machines = try virtualMachines()
        } catch {
            Issue.record("\(name) was not deleted: the machines could not be listed: \(error)")
            return
        }
        guard let machine = machines.first(where: { $0.name == name }) else { return }
        // A revert or restart in flight starts the machine again after its forced stop, and refuses the delete until it
        // ends.
        let deadline = ContinuousClock.now + Self.deleteBound
        while powerOff(machine.id, named: name), let refused = failure(["vm", "delete", name]) {
            guard ContinuousClock.now < deadline else {
                powerOff(machine.id, named: name)
                Issue.record("\(name) was not deleted: \(refused)")
                return
            }
            print("\(name) was not deleted yet: \(refused)")
            Thread.sleep(forTimeInterval: 1)
        }
    }

    // The workers that run a machine, by the arguments a worker is launched with.
    func workers(of id: VirtualMachineID) -> [Int32] {
        guard let found = try? run(URL(filePath: "/usr/bin/pgrep"), "-f", "OSMatesWorker --machine \(id)") else {
            return []
        }
        return found.split(whereSeparator: \.isNewline).compactMap { Int32($0) }
    }

    // A cut of osmatesd must leave these running (ADR-0010).
    func runningMachines() throws -> [(name: String, worker: Int32)] {
        try virtualMachines().compactMap { status in
            guard status.state == .running || status.state == .paused, let worker = status.workerProcessIdentifier
            else { return nil }
            return (status.name, worker)
        }
    }

    // What osmatesd keeps in a library machine's config.json, beyond what `vm info` prints of it.
    func stored(_ name: String) throws -> MachineConfiguration {
        let bundle = try #require(try info(of: name).bundle, "\(name) has no bundle")
        return try MachineConfiguration.decode(
            Data(contentsOf: MachineBundle(url: URL(filePath: bundle)).configuration))
    }

    func info(of name: String) throws -> MachineInfo {
        let decoder = PublishedJSON.decoder()
        return try decoder.decode(MachineInfo.self, from: Data(run(cli, "vm", "info", name, "--json").utf8))
    }

    // A `vm create` that runs while the test looks at its creation.
    func startCreating(_ arguments: [String], input: String? = nil) throws -> Process {
        let process = Process()
        process.executableURL = cli
        process.arguments = ["vm", "create"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = Pipe()
        let standardInput = Pipe()
        process.standardInput = standardInput
        try process.run()
        if let input {
            standardInput.fileHandleForWriting.write(Data(input.utf8))
        }
        try standardInput.fileHandleForWriting.close()
        return process
    }

    // Asking starts the daemon if it is not running.
    func daemonProcessIdentifier() throws -> Int32 {
        struct Status: Decodable {
            struct Service: Decodable { var processIdentifier: Int32 }
            var service: Service
        }
        return try JSONDecoder().decode(Status.self, from: Data(run(cli, "status", "--json").utf8)).service
            .processIdentifier
    }

    func registerDaemon() throws {
        try refuseMachinesStartingAtLogin()
        try run(appExecutable, "--register-daemon")
    }

    // Another build with the same bundle identifier, such as Xcode's in DerivedData, can own the LaunchAgent, and
    // its daemon may not understand this build's CLI.
    func ensureDaemonRunsFromApp() throws {
        let editionChanged = try setRunEdition()
        if (try? daemonExecutable())?.hasPrefix(app.path) == true, (try? daemonPredatesBuild()) == false {
            if editionChanged {
                try run(URL(filePath: "/bin/launchctl"), "kickstart", "-k", "gui/\(getuid())/\(Self.daemonLabel)")
            }
            return
        }
        try run(
            URL(
                filePath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/"
                    + "Support/lsregister"), "-f", app.path)
        try registerDaemon()
        try run(URL(filePath: "/bin/launchctl"), "kickstart", "-k", "gui/\(getuid())/\(Self.daemonLabel)")
        let executable = try daemonExecutable() ?? "unknown"
        guard executable.hasPrefix(app.path) else {
            throw CommandFailure(command: "osmatesd", output: "runs from \(executable), not from \(app.path)")
        }
    }

    // A Debug osmatesd with the private package follows its account, signed out here, so Pro suites need TestEdition.
    // The default is per user, read by every checkout's Debug osmatesd, so a run sets it only while it lasts.
    static let carriesPrivatePackage = FileManager.default.fileExists(
        atPath: repository.appending(path: "Packages/OSMatesEdition/Pro/Package.swift").path)

    static let proEntitlement = Entitlement(
        edition: .pro, basis: .account, features: Set(EditionFeature.allCases.filter { $0.edition == .pro }))

    var proEdition: URL { workDirectory.appending(path: "pro-edition.json") }

    static func isRunEdition(_ path: String) -> Bool { path.hasSuffix("/integration/pro-edition.json") }

    var testEdition: String? {
        (try? run(URL(filePath: "/usr/bin/defaults"), "read", Self.daemonLabel, "TestEdition"))?
            .trimmingCharacters(in: .newlines)
    }

    // Pro with the private package; without it, no Pro edition that a run cut short left in any checkout. True when
    // it changed the default, which osmatesd reads at its launch only.
    func setRunEdition() throws -> Bool {
        let named = testEdition
        guard Self.carriesPrivatePackage else {
            guard let named, Self.isRunEdition(named) else { return false }
            deleteDefault(Self.daemonLabel, "TestEdition")
            return true
        }
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(Self.proEntitlement).write(to: proEdition, options: .atomic)
        guard named != proEdition.path else { return false }
        try writeDefault(Self.daemonLabel, "TestEdition", proEdition.path)
        return true
    }

    // The default before the run, for `putBackEdition(_:)`; a Pro edition a run left counts as none.
    var editionBeforeRun: String? { testEdition.flatMap { Self.isRunEdition($0) ? nil : $0 } }

    func putBackEdition(_ named: String?) {
        guard Self.carriesPrivatePackage else { return }
        if let named {
            try? writeDefault(Self.daemonLabel, "TestEdition", named)
        } else {
            deleteDefault(Self.daemonLabel, "TestEdition")
        }
        if isDaemonRegistered {
            _ = try? run(URL(filePath: "/bin/launchctl"), "kickstart", "-k", "gui/\(getuid())/\(Self.daemonLabel)")
        }
    }

    // A daemon that was already running keeps the code it started with after the app is built again.
    func daemonPredatesBuild() throws -> Bool {
        guard let started = Self.started(try daemonProcessIdentifier()) else { return true }
        return started < (try built(app.appending(path: "Contents/Helpers/osmatesd")))
    }

    // So does a worker started before this date.
    func workerBuilt() throws -> Date {
        try built(app.appending(path: "Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker"))
    }

    // nil when there is no such process.
    static func started(_ process: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    }

    private func built(_ executable: URL) throws -> Date {
        try FileManager.default.attributesOfItem(atPath: executable.path)[.modificationDate] as? Date ?? .distantFuture
    }

    func daemonExecutable() throws -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(try daemonProcessIdentifier(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func unregisterDaemon() throws {
        try run(appExecutable, "--unregister-daemon")
    }

    // A wait holds while the Mac sleeps, as the machine does (ADR-0109).
    func eventually(
        timeout: Duration = .seconds(30), every interval: Duration = .seconds(1), _ condition: () throws -> Bool
    ) async throws -> Bool {
        try await Waiting.until(on: SuspendingClock(), timeout: timeout, every: interval, condition)
    }

    var isDaemonRegistered: Bool {
        (try? run(URL(filePath: "/bin/launchctl"), "print", "gui/\(getuid())/\(Self.daemonLabel)")) != nil
    }

    // osmatesd stops without ending, so that nothing watches its machines' owners until `killDaemon()` (ADR-0124).
    func pauseDaemon() throws {
        try run(URL(filePath: "/bin/launchctl"), "kill", "SIGSTOP", "gui/\(getuid())/\(Self.daemonLabel)")
    }

    // launchd starts the next daemon for the check, which a build elsewhere that LaunchServices knows could own.
    func killDaemon() throws {
        try run(URL(filePath: "/bin/launchctl"), "kill", "SIGKILL", "gui/\(getuid())/\(Self.daemonLabel)")
        try ensureDaemonRunsFromApp()
    }

    @discardableResult
    func run(_ executable: URL, _ arguments: String..., timeout: Duration = commandTimeout) throws -> String {
        try IntegrationEnvironment.run(executable, arguments, timeout: timeout)
    }

    // A time limit cannot end a test that waits on a process, so a command that hangs, as `vm text` once did inside
    // Vision, would hold up every suite after it.
    static let commandTimeout = Duration.seconds(600)

    @discardableResult
    static func run(
        _ executable: URL, _ arguments: [String], input: String? = nil, in directory: URL? = nil,
        timeout: Duration = commandTimeout
    ) throws -> String {
        let command = ([executable.lastPathComponent] + arguments).joined(separator: " ")
        let ended = try finished(executable, arguments, input: input, in: directory, timeout: timeout)
        if ended.timedOut {
            throw CommandFailure(command: command, output: "did not end in \(timeout)")
        }
        guard ended.status == 0 else {
            throw CommandFailure(
                command: command, output: String(bytes: ended.errorData + ended.outputData, encoding: .utf8) ?? "",
                status: ended.status)
        }
        return String(bytes: ended.outputData, encoding: .utf8) ?? ""
    }

    // How a command ended and what it printed, whatever its status, ended at `timeout` like `run`.
    struct Finished {
        var status: Int32
        var outputData: Data
        var errorData: Data
        var took: Duration
        var timedOut: Bool

        var worked: Bool { status == 0 && !timedOut }
        var output: String { String(decoding: outputData, as: UTF8.self) }
        var errors: String { String(decoding: errorData, as: UTF8.self) }
    }

    static func finished(
        _ executable: URL, _ arguments: [String], input: String? = nil, in directory: URL? = nil,
        timeout: Duration = commandTimeout
    ) throws -> Finished {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        let errors = Pipe()
        let standardInput = Pipe()
        process.standardOutput = output
        process.standardError = errors
        if input != nil {
            process.standardInput = standardInput
        }
        let started = ContinuousClock.now
        try process.run()
        let deadline = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeout.components.seconds), execute: deadline)
        defer { deadline.cancel() }
        if let input {
            standardInput.fileHandleForWriting.write(Data(input.utf8))
            try standardInput.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let took = ContinuousClock.now - started
        let ended = Finished(
            status: process.terminationStatus, outputData: data, errorData: errorData, took: took,
            timedOut: process.terminationReason == .uncaughtSignal && took >= timeout)
        if executable.lastPathComponent == "osmates" {
            expectOutput(ended, arguments)
        }
        return ended
    }

    // docs/reference of the checkout, whose schemas every --json output meets (ADR-0130).
    static let reference = Result { try ReferenceVocabulary(repository: repository) }

    // A command with --json prints what its schema says, strictly: its output, its alternative when the flag is given,
    // or each line. On a failure but a usage error, standard error's last line is the error object, and standard output
    // holds nothing but a check's result or the lines before it (ADR-0130).
    static func expectOutput(_ ended: Finished, _ arguments: [String]) {
        let own = Array(arguments.prefix { $0 != "--" })
        guard own.contains("--json"), !ended.timedOut, ended.status != 64 else { return }
        let command = "osmates \(arguments.joined(separator: " "))"
        let reference: ReferenceVocabulary
        do {
            reference = try Self.reference.get()
        } catch {
            Issue.record("docs/reference cannot be read: \(error)")
            return
        }
        let path = reference.command(of: own)
        if let tool = reference.toolCommands[path] {
            expectToolOutput(ended, own, tool: tool, command, reference)
            return
        }
        guard let declared = reference.jsonCommands[path] else {
            Issue.record("`\(command)` takes --json, which api.json does not list for \(path.joined(separator: " "))")
            return
        }
        if ended.status == 0 || (declared.checks && !ended.outputData.isEmpty) || declared.lines {
            let alternative = declared.alternative.flatMap { own.contains("--\($0.flag)") ? $0.output : nil }
            expect(
                ended.outputData, meets: alternative ?? declared.output, lines: declared.lines,
                stored: path == ["audit", "show"], command, reference)
        }
        guard ended.status != 0 else { return }
        let last = ended.errors.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if let error = reference.cliError {
            expect(Data(last.utf8), meets: error, lines: false, command, reference)
        }
        if !declared.checks && !declared.lines {
            #expect(ended.outputData.isEmpty, "`\(command)` printed a result and failed: \(ended.output)")
        }
    }

    // An `osmates agent` command prints its tool's structured content, or for `call` the named tool's; a failure ends
    // standard error with MCP's error object, and a failed check prints its fields first (ADR-0143).
    static func expectToolOutput(
        _ ended: Finished, _ own: [String], tool: String, _ command: String, _ reference: ReferenceVocabulary
    ) {
        let named = tool == "<tool>" ? own.drop { $0 != "call" }.dropFirst().first ?? "" : tool
        guard let output = reference.toolOutputs[named] else {
            Issue.record("`\(command)` runs \(named), whose output api.json does not list")
            return
        }
        if ended.status == 0 || !ended.outputData.isEmpty {
            expect(ended.outputData, meets: output, lines: false, command, reference)
        }
        guard ended.status != 0, let error = reference.mcpError else { return }
        let last = ended.errors.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        expect(Data(last.utf8), meets: error, lines: false, command, reference)
    }

    // A line of `audit show` that is no record passes as it is stored (ADR-0098); any other line is JSON.
    static func expect(
        _ data: Data, meets path: String, lines: Bool, stored: Bool = false, _ command: String,
        _ reference: ReferenceVocabulary
    ) {
        do {
            let validator = try reference.schema(at: path)
            var values: [Any] = []
            if lines {
                for line in data.split(separator: UInt8(ascii: "\n")) {
                    if let value = try? JSONSerialization.jsonObject(with: Data(line), options: .fragmentsAllowed) {
                        values.append(value)
                    } else if !stored {
                        Issue.record(
                            "`\(command)` printed a line that is no JSON: \(String(decoding: line, as: UTF8.self))")
                    }
                }
            } else {
                values = [try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)]
            }
            for value in values {
                let violations = validator.violations(of: value, mode: .strict)
                #expect(violations.isEmpty, "`\(command)` against \(path): \(violations)")
            }
        } catch {
            Issue.record("`\(command)` printed no JSON for \(path): \(error)")
        }
    }
}

struct CommandFailure: Error, CustomStringConvertible {
    var command: String
    var output: String
    var status: Int32?

    var description: String {
        "`\(command)` failed: \(output)"
    }
}

extension MachineDetails {
    // The spec osmatesd starts a machine `vm create --json` printed with, from its bundle's config.json.
    func spec(in bundle: MachineBundle) throws -> VirtualMachineSpec {
        try MachineConfiguration.decode(Data(contentsOf: bundle.configuration)).spec(in: bundle)
    }
}

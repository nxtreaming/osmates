import Foundation
import OSMatesDomain
import Testing

/// A signed build of OSMates and the test guest, located through the environment that `make integration`
/// sets. Tests that need it are skipped when it is absent.
struct IntegrationEnvironment: Sendable {
    static let current: IntegrationEnvironment? = {
        let environment = ProcessInfo.processInfo.environment
        guard let app = environment["OSMATES_APP"], let guest = environment["OSMATES_TEST_GUEST"] else { return nil }
        return IntegrationEnvironment(app: URL(filePath: app), guest: URL(filePath: guest))
    }()

    static let isAvailable = current != nil

    let app: URL
    let guest: URL

    var cli: URL { app.appending(path: "Contents/Helpers/osmates") }
    var appExecutable: URL { app.appending(path: "Contents/MacOS/OSMates") }
    var workDirectory: URL {
        guest.deletingLastPathComponent().deletingLastPathComponent().appending(path: "integration")
    }

    static let daemonLabel = "com.osmates.OSMates.Daemon"
}

extension IntegrationEnvironment {
    /// Writes a spec for a test-guest machine and returns its file and the spec itself.
    func makeMachine(
        named name: String,
        network: NetworkAttachment? = nil,
        display: DisplaySpec? = nil,
        kernelOptions: String = ""
    ) throws -> (url: URL, spec: VirtualMachineSpec) {
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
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
            serialConsoleLog: workDirectory.appending(path: "\(name).console.log")
        )
        let url = workDirectory.appending(path: "\(name).json")
        try JSONEncoder().encode(spec).write(to: url)
        return (url, spec)
    }

    /// Starts the machine through the command-line tool and waits for it to report running.
    func start(_ machine: (url: URL, spec: VirtualMachineSpec)) throws {
        try run(cli, "vm", "start", machine.url.path, "--wait", "30")
    }

    func virtualMachines() throws -> [VirtualMachineStatus] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([VirtualMachineStatus].self, from: Data(run(cli, "vm", "list", "--json").utf8))
    }

    func status(of spec: VirtualMachineSpec) throws -> VirtualMachineStatus? {
        try virtualMachines().first { $0.id == spec.id }
    }

    /// The machine's console log so far, with Unix line endings.
    func console(of spec: VirtualMachineSpec) -> String {
        guard let url = spec.serialConsoleLog, let log = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        return log.replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Waits until a line of the machine's console log contains `marker`, and returns that line.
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

    /// The guest's IPv4 address, from the line the test guest prints once its network is up.
    func guestAddress(of spec: VirtualMachineSpec) async throws -> String? {
        try await address(after: "OSMATES-TEST-GUEST ready address=", in: spec)
    }

    /// The address the guest obtained after its link last came back up, for example after the host moved it to
    /// another network.
    func renewedAddress(of spec: VirtualMachineSpec) async throws -> String? {
        try await address(after: "OSMATES-TEST-GUEST renewed address=", in: spec)
    }

    private func address(after marker: String, in spec: VirtualMachineSpec) async throws -> String? {
        let line = try await waitForConsole(spec, containing: marker)
        guard let address = line?.split(separator: "=").last.map(String.init), address != "none" else { return nil }
        return address
    }

    /// The test guest's HTTP reply on port 8080, or nil when nothing answers.
    ///
    /// Uses curl rather than URLSession: macOS Local Network privacy blocks URLSession in the test process from
    /// reaching guest addresses ("Local network prohibited"), and the test runner cannot ask for that permission.
    func httpReply(from address: String) async -> String? {
        let reply = try? run(URL(filePath: "/usr/bin/curl"), "--silent", "--max-time", "5", "http://\(address):8080/")
        let text = reply?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }

    /// Runs `command` in the guest over SSH, as `user` with the private key `key`.
    func ssh(_ address: String, user: String, key: URL, _ command: String) throws -> String {
        try run(
            URL(filePath: "/usr/bin/ssh"), "-i", key.path, "-o", "StrictHostKeyChecking=no", "-o",
            "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=5", "-o", "BatchMode=yes",
            "\(user)@\(address)", command
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A new SSH key pair in the work directory, for logging in to guests.
    func makeSSHKey(named name: String) throws -> URL {
        let key = workDirectory.appending(path: name)
        try? FileManager.default.removeItem(at: key)
        try? FileManager.default.removeItem(at: key.appendingPathExtension("pub"))
        try run(URL(filePath: "/usr/bin/ssh-keygen"), "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key.path)
        return key
    }

    /// Shuts the machine down through the service, and quits its worker directly if the service no longer
    /// knows it.
    func stop(_ spec: VirtualMachineSpec) {
        _ = try? run(cli, "vm", "stop", spec.id.description)
        _ = try? run(URL(filePath: "/usr/bin/pkill"), "-f", "OSMatesWorker --machine \(spec.id)")
    }

    /// The process identifier of the running `osmatesd`; asking starts the daemon if it is not running.
    func daemonProcessIdentifier() throws -> Int32 {
        struct Status: Decodable { var processIdentifier: Int32 }
        return try JSONDecoder().decode(Status.self, from: Data(run(cli, "status", "--json").utf8)).processIdentifier
    }

    func registerDaemon() throws {
        try run(appExecutable, "--register-daemon")
    }

    /// Makes launchd run the daemon from the app under test. Another build of the app, such as Xcode's in
    /// DerivedData, has the same bundle identifier and can own the LaunchAgent, and the tests would then run
    /// against that build's code.
    func ensureDaemonRunsFromApp() throws {
        if try daemonExecutable()?.hasPrefix(app.path) == true { return }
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

    /// The path of the running daemon's executable; asking starts the daemon if it is not running.
    func daemonExecutable() throws -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(try daemonProcessIdentifier(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    func unregisterDaemon() throws {
        try run(appExecutable, "--unregister-daemon")
    }

    /// Polls `condition` once a second until it holds or `timeout` passes, and returns whether it held.
    func eventually(timeout: Duration = .seconds(30), _ condition: () throws -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if (try? condition()) == true { return true }
            try await Task.sleep(for: .seconds(1))
        }
        return try condition()
    }

    var isDaemonRegistered: Bool {
        (try? run(URL(filePath: "/bin/launchctl"), "print", "gui/\(getuid())/\(Self.daemonLabel)")) != nil
    }

    func killDaemon() throws {
        try run(URL(filePath: "/bin/launchctl"), "kill", "SIGKILL", "gui/\(getuid())/\(Self.daemonLabel)")
    }

    @discardableResult
    func run(_ executable: URL, _ arguments: String...) throws -> String {
        try IntegrationEnvironment.run(executable, arguments)
    }

    @discardableResult
    static func run(_ executable: URL, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(bytes: errorData + data, encoding: .utf8) ?? ""
            throw CommandFailure(
                command: ([executable.lastPathComponent] + arguments).joined(separator: " "), output: message)
        }
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}

struct CommandFailure: Error, CustomStringConvertible {
    var command: String
    var output: String

    var description: String {
        "`\(command)` failed: \(output)"
    }
}

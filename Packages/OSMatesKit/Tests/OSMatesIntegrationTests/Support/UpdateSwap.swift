import Darwin
import Foundation
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// The build under test, A, installed at <work>/update/OSMates.app and registered from there, and the app
// `make update-variant` builds, B, which `swap()` renames over it with RENAME_SWAP before it deletes the swapped-out A,
// as Sparkle installs an update and cleans up (ADR-0093). `restore()` puts OSMATES_APP's osmatesd back.
struct UpdateSwap {
    static let variant = IntegrationEnvironment.setting("OSMATES_UPDATE_VARIANT").map { URL(filePath: $0) }
    static let lsregister = URL(
        filePath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/"
            + "lsregister")

    // What `osmates status --json` prints (ADR-0093 point 15).
    struct Report: Decodable {
        struct Build: Decodable {
            var version: String
            var signature: String
        }

        struct Service: Decodable {
            var build: Build
            var application: String
            var processIdentifier: Int32
            var phase: String
        }

        struct Plan: Decodable {
            var phase: String
            var items: [Item]
        }

        struct Item: Decodable {
            var id: String
            var name: String
            var kind: String
            var state: String
            var holds: Bool
            var step: String
            var build: String?
            var refusal: String?
        }

        var installed: Build?
        var service: Service
        var plan: Plan
    }

    let environment: IntegrationEnvironment
    let folder: URL
    let earlierVersion: String
    let nextVersion: String

    var installed: URL { folder.appending(path: "OSMates.app") }
    var staged: URL { folder.appending(path: "staged/OSMates.app") }
    // The command-line tool and app at the install path: A before the swap, B after it.
    var current: IntegrationEnvironment { IntegrationEnvironment(app: installed, guest: environment.guest) }
    var next: IntegrationEnvironment {
        IntegrationEnvironment(app: Self.variant ?? installed, guest: environment.guest)
    }

    static func version(of app: URL) throws -> String {
        let plist = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let values = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        return try #require(values?["CFBundleShortVersionString"] as? String, "\(app.path)'s version")
    }

    // Refuses to start while osmatesd runs a machine this suite did not start.
    static func prepare(_ environment: IntegrationEnvironment) throws -> UpdateSwap {
        let variant = try #require(variant, "Set OSMATES_UPDATE_VARIANT; make update-variant builds it.")
        let running = try environment.virtualMachines().filter { !$0.state.isFinal }.map(\.name)
        try #require(
            running.isEmpty, "osmatesd runs \(running.joined(separator: ", ")), which this suite did not start")
        // osmatesd and proc_pidpath name the app with links resolved, and the work folder is under .cache's.
        let folder = environment.workDirectory.appending(path: "update")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(
            at: folder.appending(path: "staged"), withIntermediateDirectories: true)
        let swap = UpdateSwap(
            environment: environment, folder: folder.resolvingSymlinksInPath(),
            earlierVersion: try version(of: environment.app), nextVersion: try version(of: variant))
        try #require(swap.earlierVersion != swap.nextVersion, "the variant has the version under test")
        try environment.run(URL(filePath: "/usr/bin/ditto"), environment.app.path, swap.installed.path)
        try environment.run(URL(filePath: "/usr/bin/ditto"), variant.path, swap.staged.path)
        try swap.register(swap.current)
        return swap
    }

    // An unregister ends the running osmatesd; launchd may still remove its job when the register comes.
    func register(_ copy: IntegrationEnvironment) throws {
        try environment.run(Self.lsregister, "-f", copy.app.path)
        _ = try? copy.unregisterDaemon()
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            do {
                try copy.registerDaemon()
                break
            } catch  where ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        try environment.run(
            URL(filePath: "/bin/launchctl"), "kickstart", "-k", "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
        let executable = try copy.daemonExecutable() ?? "unknown"
        guard executable.hasPrefix(copy.app.path) else {
            throw CommandFailure(command: "osmatesd", output: "runs from \(executable), not from \(copy.app.path)")
        }
    }

    // B takes A's place in one rename, and A's copy is deleted as Sparkle's cleanup does.
    @discardableResult
    func swap() throws -> Date {
        let swapped = renamex_np(staged.path, installed.path, UInt32(RENAME_SWAP))
        try #require(swapped == 0, "RENAME_SWAP: \(String(cString: strerror(errno)))")
        try FileManager.default.removeItem(at: staged)
        return .now
    }

    // `osmates status --json` from the install path, which reads any build's osmatesd.
    func report() throws -> Report {
        try JSONDecoder().decode(Report.self, from: Data(current.run(current.cli, "status", "--json").utf8))
    }

    // The same from the earlier build's own tool, whose requests leave an earlier osmatesd that holds nothing running.
    func earlierReport() throws -> Report {
        try JSONDecoder().decode(
            Report.self, from: Data(environment.run(environment.cli, "status", "--json").utf8))
    }

    // The copy whose command-line tool the running osmatesd serves.
    func serving() -> IntegrationEnvironment {
        (try? earlierReport().service.build.version) == earlierVersion ? environment : current
    }

    func finish(_ choices: [String: String] = [:], from app: URL? = nil) throws -> IntegrationEnvironment.Finished {
        let executable = (app ?? installed).appending(path: "Contents/MacOS/OSMates")
        let arguments =
            ["--finish-update"] + choices.sorted { $0.key < $1.key }.flatMap { ["--choose", "\($0)=\($1)"] }
        let finished = try IntegrationEnvironment.finished(executable, arguments, timeout: .seconds(900))
        print("--finish-update exited \(finished.status):\n\(finished.output)\(finished.errors)")
        return finished
    }

    // A finish the test stops on its way.
    func startFinishing() throws -> Process {
        let process = Process()
        process.executableURL = installed.appending(path: "Contents/MacOS/OSMates")
        process.arguments = ["--finish-update"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    // A library Debian 13 machine under A, headless, its agent answering.
    func makeDebian(_ prefix: String) throws -> String {
        let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
        try current.run(current.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
        try current.run(current.cli, "vm", "start", name, "--no-window", "--wait", "agent")
        return name
    }

    func bundle(of name: String) throws -> MachineBundle {
        let machine = try #require(try serving().virtualMachines().first { $0.name == name }, "\(name) is listed")
        return MachineBundle(library: FileMachineStore.defaultLibrary, id: machine.id)
    }

    // Through whichever build serves. The app osmatesd opened goes first: it finishes the update once the machine
    // stops, which would replace osmatesd in the middle of the delete.
    func delete(_ name: String) {
        closeApps()
        serving().delete(name)
    }

    // The apps osmatesd opened and the finishes a test left.
    func closeApps() {
        if let found = try? environment.run(URL(filePath: "/usr/bin/pgrep"), "-f", "\(installed.path)/Contents/MacOS") {
            for pid in found.split(whereSeparator: \.isNewline).compactMap({ Int32($0) }) {
                kill(pid, SIGKILL)
            }
        }
    }

    // The machines are deleted by then.
    func restore() {
        closeApps()
        do {
            try register(environment)
        } catch {
            Issue.record("OSMATES_APP's osmatesd was not put back: \(error)")
        }
        _ = try? environment.run(Self.lsregister, "-u", installed.path)
        try? FileManager.default.removeItem(at: folder)
    }

    static func bootID(of name: String, in environment: IntegrationEnvironment) throws -> String {
        try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
    }

    // A, the build under test, staged as the next build, so that `swap()` puts it back over B, as a person going back
    // drags the earlier version over the later one (ADR-0094).
    func stageEarlier() throws {
        try environment.run(URL(filePath: "/usr/bin/ditto"), environment.app.path, staged.path)
    }

    // The snapshots a machine's first start on `version` took first (ADR-0094).
    static func beforeUpdateSnapshots(of name: String, to version: String, in copy: IntegrationEnvironment) throws
        -> [SnapshotRecord]
    {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            [SnapshotDetails].self, from: Data(copy.run(copy.cli, "snapshot", "list", name, "--json").utf8)
        ).map(\.record).filter { snapshot in
            if case .beforeUpdate(_, let to) = snapshot.origin { to.version == version } else { false }
        }
    }

    // A file on the guest's disk, written through to it, which a revert to a snapshot of that disk brings back.
    static func writeMarker(
        _ name: String, value: String, system: GuestOperatingSystem = .linux, in copy: IntegrationEnvironment
    ) throws {
        switch system {
        case .windows:
            _ = try copy.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "Set-Content -Path C:\\ProgramData\\it-rl16.txt -Value '\(value)' -NoNewline; Write-VolumeCache C")
        case .linux, .macOS:
            _ = try copy.guestOutput(name, "sh", "-c", "echo \(value) > /var/tmp/it-rl16 && sync")
        }
    }

    static func marker(of name: String, system: GuestOperatingSystem = .linux, in copy: IntegrationEnvironment) throws
        -> String
    {
        switch system {
        case .windows:
            try copy.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command", "Get-Content -Raw C:\\ProgramData\\it-rl16.txt")
        case .linux, .macOS:
            try copy.guestOutput(name, "cat", "/var/tmp/it-rl16")
        }
    }

    // ADR-0094's checks once B runs the machine: one snapshot before its first start on B, taken after the swap and
    // before B's worker started, and B recorded. Returns that snapshot.
    func checkSavedBeforeB(_ name: String, swapped: Date, sourceLocation: SourceLocation = #_sourceLocation) throws
        -> SnapshotRecord?
    {
        let saved = try Self.beforeUpdateSnapshots(of: name, to: nextVersion, in: current)
        #expect(saved.count == 1, "\(saved)", sourceLocation: sourceLocation)
        let info = try current.info(of: name)
        #expect(
            info.configuration?.lastBuild?.version == nextVersion,
            "\(String(describing: info.configuration?.lastBuild))",
            sourceLocation: sourceLocation)
        guard let snapshot = saved.first else { return nil }
        #expect(snapshot.name == "Before OSMates \(nextVersion)", sourceLocation: sourceLocation)
        // manifest.json keeps whole seconds.
        #expect(snapshot.createdAt >= swapped.addingTimeInterval(-1), sourceLocation: sourceLocation)
        let worker = try #require(info.status.workerProcessIdentifier, sourceLocation: sourceLocation)
        let started = try #require(IntegrationEnvironment.started(worker), sourceLocation: sourceLocation)
        #expect(
            snapshot.createdAt <= started.addingTimeInterval(1), "taken \(snapshot.createdAt), B's worker \(started)",
            sourceLocation: sourceLocation)
        print("\(name)'s snapshot before B: \(snapshot.createdAt), \(snapshot.contents).")
        return snapshot
    }

    // The machine's last event before the revert, after which its events tell how it came back.
    @discardableResult
    func revert(_ name: String, to snapshot: SnapshotRecord, in copy: IntegrationEnvironment) throws -> UInt64 {
        let before = try copy.lastEvent(of: name)
        let started = ContinuousClock.now
        try copy.run(copy.cli, "snapshot", "revert", name, snapshot.id.uuidString, timeout: .seconds(900))
        print("\(name)'s revert to \(snapshot.name) returned after \(ContinuousClock.now - started).")
        return before
    }
}

// An `osmates mcp` process a test reads every line of, in either era of MCP, with the notifications it sends between
// answers (ADR-0093 point 15).
final class MCPLines: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let state = Locked((buffer: Data(), lines: [Data](), ended: false))
    private var nextID = 0

    init(cli: URL) throws {
        process.executableURL = cli
        process.arguments = ["mcp", "--profile", "full"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [state] handle in
            let data = handle.availableData
            state.withLock { state in
                guard !data.isEmpty else {
                    state.ended = true
                    return
                }
                state.buffer.append(data)
                while let newline = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    state.lines.append(Data(state.buffer[..<newline]))
                    state.buffer = Data(state.buffer[(newline + 1)...])
                }
            }
        }
        try process.run()
    }

    var processIdentifier: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    static var modernMeta: [String: Any] {
        [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        ]
    }

    func send(_ message: [String: Any]) throws {
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
    }

    private func messages() -> [[String: Any]] {
        state.withLock { $0.lines }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    // The whole answer, a result or an error, within `timeout`.
    func request(_ method: String, _ params: [String: Any], modern: Bool, timeout: Duration = .seconds(600))
        async throws
        -> [String: Any]
    {
        nextID += 1
        let id = nextID
        var params = params
        if modern {
            params["_meta"] = Self.modernMeta
        }
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let answer = messages().first(where: { $0["id"] as? Int == id }) {
                return answer
            }
            guard !state.withLock({ $0.ended }) else { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CommandFailure(command: "osmates mcp", output: "did not answer \(method) \(id)")
    }

    func initialize(_ version: String) async throws -> [String: Any] {
        let answer = try await request(
            "initialize",
            [
                "protocolVersion": version, "capabilities": [String: Any](),
                "clientInfo": ["name": "integration-test", "version": "1"],
            ], modern: false)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return answer
    }

    func call(_ tool: String, _ arguments: [String: Any], modern: Bool) async throws -> [String: Any] {
        try await request("tools/call", ["name": tool, "arguments": arguments], modern: modern)
    }

    func notifications(_ method: String) -> [[String: Any]] {
        messages().filter { $0["method"] as? String == method && $0["id"] == nil }
    }

    static func text(of answer: [String: Any]) -> String {
        guard let result = answer["result"] as? [String: Any] else {
            return ((answer["error"] as? [String: Any])?["message"] as? String) ?? "\(answer)"
        }
        return ((result["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
    }

    static func serverVersion(of answer: [String: Any]) -> String? {
        let meta = (answer["result"] as? [String: Any])?["_meta"] as? [String: Any]
        return (meta?["io.modelcontextprotocol/serverInfo"] as? [String: Any])?["version"] as? String
    }

    func close() {
        try? input.fileHandleForWriting.close()
        let deadline = Date.now.addingTimeInterval(10)
        while process.isRunning, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        output.fileHandleForReading.readabilityHandler = nil
    }
}

import Foundation
import OSMatesApplication
import OSMatesDomain

// `tailscale status --json` and `tailscale cert`, Tailscale's own commands; OSMates doesn't bundle, configure or start
// Tailscale (ADR-0174).
public struct TailscaleCommand: TailnetSource {
    // The app's command line first, then the open-source daemon's from Homebrew or a package.
    public static let candidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]
    static let outputLimit = 1 << 20
    static let timeout: Duration = .seconds(60)

    let executable: @Sendable () -> URL?

    public init(executable: @escaping @Sendable () -> URL? = TailscaleCommand.find) {
        self.executable = executable
    }

    public static func find() -> URL? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(filePath: $0) }
    }

    public func status() async throws(TailnetProblem) -> TailnetSelf {
        let output = try await run(["status", "--json"])
        guard output.status == 0 else { throw .notConnected }
        return try Self.parseStatus(output.standardOutput)
    }

    // Standard output keeps the key out of any file: the sandboxed Tailscale app writes files into its own container.
    public func certificate(for name: TailnetName) async throws(TailnetProblem) -> String {
        let output = try await run(["cert", "--cert-file", "-", "--key-file", "-", name.rawValue])
        guard output.status == 0, let pem = String(data: output.standardOutput, encoding: .utf8) else {
            let said = GuestText.printable(String(decoding: output.standardError.prefix(512), as: UTF8.self))
            throw .certificate(said.isEmpty ? "it exited with status \(output.status)" : said)
        }
        return pem
    }

    // The fields this needs; the rest of the format changes between Tailscale's releases.
    static func parseStatus(_ data: Data) throws(TailnetProblem) -> TailnetSelf {
        struct Status: Decodable {
            struct Peer: Decodable {
                var dnsName: String?
                var tailscaleIPs: [String]?
                // The node's capabilities: the map's keys, and the older list.
                var capMap: [String: AnyDecodable?]?
                var capabilities: [String]?

                enum CodingKeys: String, CodingKey {
                    case dnsName = "DNSName"
                    case tailscaleIPs = "TailscaleIPs"
                    case capMap = "CapMap"
                    case capabilities = "Capabilities"
                }
            }
            var backendState: String?
            var own: Peer?
            var certDomains: [String]?

            enum CodingKeys: String, CodingKey {
                case backendState = "BackendState"
                case own = "Self"
                case certDomains = "CertDomains"
            }
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { throw .notConnected }
        guard status.backendState == "Running", let peer = status.own,
            let name = peer.dnsName.flatMap(TailnetName.init)
        else { throw .notConnected }
        let addresses = (peer.tailscaleIPs ?? []).compactMap { OSMatesDomain.IPAddress($0) }
        let issues = (status.certDomains ?? []).contains { TailnetName($0) == name }
        guard !addresses.isEmpty else { throw .notConnected }
        let capabilities = Set((peer.capMap.map { Array($0.keys) } ?? []) + (peer.capabilities ?? []))
        return TailnetSelf(
            name: name, addresses: addresses, issuesCertificates: issues,
            canFunnel: capabilities.contains(funnelCapability))
    }

    // tailcfg's NodeAttrFunnel, which the tailnet's policy gives a node it lets use Funnel.
    static let funnelCapability = "funnel"

    // Any JSON value, read and left alone.
    struct AnyDecodable: Decodable {
        init(from decoder: any Decoder) throws {}
    }

    struct Output: Sendable {
        var status: Int32
        var standardOutput: Data
        var standardError: Data
    }

    private func run(_ arguments: [String]) async throws(TailnetProblem) -> Output {
        guard let executable = executable() else { throw .noTailscale }
        do {
            return try await Self.run(executable, arguments)
        } catch {
            throw .noTailscale
        }
    }

    // Bounded in time and size; no shell, and no environment of the helper's beyond the person's home.
    static func run(_ executable: URL, _ arguments: [String]) async throws -> Output {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "TMPDIR"].contains($0.key)
        }
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let killer = Task {
            try? await Task.sleep(for: timeout)
            if process.isRunning { process.terminate() }
        }
        defer { killer.cancel() }
        async let read = Self.read(output.fileHandleForReading, process: process)
        async let readErrors = Self.read(errors.fileHandleForReading, process: process)
        let (standardOutput, standardError) = await (read, readErrors)
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                process.waitUntilExit()
                continuation.resume()
            }
        }
        return Output(
            status: process.terminationStatus, standardOutput: standardOutput, standardError: standardError)
    }

    private static func read(_ handle: FileHandle, process: Process) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var data = Data()
                while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    data.append(chunk)
                    if data.count > outputLimit {
                        process.terminate()
                        data = Data()
                        break
                    }
                }
                continuation.resume(returning: data)
            }
        }
    }
}

// The funnel OSMates adds and removes with Tailscale's documented commands: `tailscale funnel --tcp=<port>
// tcp://<target>` forwards raw TCP from the Funnel name, so TLS ends in osmates-remoted; `tailscale serve` on the same
// port takes the internet's access away, and `tailscale serve --tcp=<port> off` the forward (ADR-0194).
extension TailscaleCommand: FunnelControl {
    public func allowsFunnel() async throws(CloudProblem) -> Bool {
        do {
            return try await status().canFunnel
        } catch {
            throw .tailnet(error)
        }
    }

    public func port(_ port: UInt16, of name: TailnetName) async throws(CloudProblem) -> FunnelPort? {
        let output = try await funnelRun(["funnel", "status", "--json"])
        guard output.status == 0 else { throw .funnel(Self.said(output)) }
        return Self.parsePort(output.standardOutput, port: port, name: name)
    }

    public func add(_ record: FunnelRecord) async throws(CloudProblem) {
        let output = try await funnelRun(
            ["funnel", "--bg", "--yes", "--tcp=\(record.port)", "tcp://\(record.forward)"])
        guard output.status == 0 else { throw .funnel(Self.said(output)) }
    }

    public func remove(_ record: FunnelRecord) async throws(CloudProblem) {
        let tailnetOnly = try await funnelRun(
            ["serve", "--bg", "--yes", "--tcp=\(record.port)", "tcp://\(record.forward)"])
        guard tailnetOnly.status == 0 else { throw .funnel(Self.said(tailnetOnly)) }
        let off = try await funnelRun(["serve", "--tcp=\(record.port)", "off"])
        guard off.status == 0 else { throw .funnel(Self.said(off)) }
    }

    private func funnelRun(_ arguments: [String]) async throws(CloudProblem) -> Output {
        do {
            return try await run(arguments)
        } catch {
            throw .tailnet(error)
        }
    }

    static func said(_ output: Output) -> String {
        let said = GuestText.printable(String(decoding: output.standardError.prefix(512), as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? "it exited with status \(output.status)" : said
    }

    // The serve config `tailscale funnel status --json` prints (ipn.ServeConfig): TCP handlers by port, web servers by
    // `host:port`, the `host:port`s open to the internet, and each foreground session's own config.
    static func parsePort(_ data: Data, port: UInt16, name: TailnetName) -> FunnelPort? {
        guard let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parsePort(config, port: port, name: name, depth: 0)
    }

    private static func parsePort(_ config: [String: Any], port: UInt16, name: TailnetName, depth: Int) -> FunnelPort? {
        var found: FunnelPort?
        if let handler = (config["TCP"] as? [String: Any])?[String(port)] as? [String: Any] {
            let forward = (handler["TCPForward"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let web = handler["HTTPS"] as? Bool == true || handler["HTTP"] as? Bool == true
            found = FunnelPort(
                forward: forward, terminatesTLS: !((handler["TerminateTLS"] as? String) ?? "").isEmpty,
                servesWeb: web)
        }
        if let web = config["Web"] as? [String: Any], web.keys.contains(where: { $0.hasSuffix(":\(port)") }) {
            found = FunnelPort(forward: found?.forward, terminatesTLS: found?.terminatesTLS ?? false, servesWeb: true)
        }
        if found != nil, let open = config["AllowFunnel"] as? [String: Any],
            open["\(name.rawValue):\(port)"] as? Bool == true
        {
            found?.funnel = true
        }
        // A foreground session's use of the port is the person's own: OSMates adds none.
        if found == nil, depth == 0, let foreground = config["Foreground"] as? [String: Any] {
            for case let session as [String: Any] in foreground.values {
                if let used = parsePort(session, port: port, name: name, depth: 1) {
                    return FunnelPort(
                        forward: "\(used.forward ?? "a server") of a foreground session", servesWeb: used.servesWeb,
                        funnel: used.funnel)
                }
            }
        }
        return found
    }
}

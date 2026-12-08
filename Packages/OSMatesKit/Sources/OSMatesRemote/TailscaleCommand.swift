import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesProcess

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

    // What the command says when it cannot reach Tailscale's daemon, which then connects this Mac to no tailnet
    // (`doLocalRequestNiceError` in Tailscale's client/local).
    static let daemonUnreachable = "failed to connect to local tailscale"

    public func status() async throws(TailnetProblem) -> TailnetSelf {
        let output = try await run(["status", "--json"])
        if let failure = output.failure {
            if case .exited = failure.end, failure.said.lowercased().contains(Self.daemonUnreachable) {
                throw .notConnected
            }
            throw .commandFailed(Self.words(failure))
        }
        return try Self.parseStatus(output.standardOutput)
    }

    // Standard output keeps the key out of any file: the sandboxed Tailscale app writes files into its own container.
    public func certificate(for name: TailnetName) async throws(TailnetProblem) -> String {
        let output = try await run(["cert", "--cert-file", "-", "--key-file", "-", name.rawValue])
        if let failure = output.failure {
            throw .certificate(Self.words(failure))
        }
        guard let pem = String(data: output.standardOutput, encoding: .utf8) else {
            throw .certificate("it printed no text")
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
        var standardOutput: Data
        // Nil when the command exited with 0 in time. What it said is standard error only: `cert` prints the key.
        var failure: ToolFailure?
    }

    // Only a command missing from where Tailscale installs it is no Tailscale.
    private func run(_ arguments: [String]) async throws(TailnetProblem) -> Output {
        guard let executable = executable() else { throw .noTailscale }
        do {
            return try await Self.run(executable, arguments)
        } catch let failure as ToolFailure {
            throw .commandFailed(Self.words(failure))
        } catch {
            throw .commandFailed(String(describing: error))
        }
    }

    // Bounded in time and size; no shell, and no environment of the helper's beyond the person's home. A run that
    // printed past `outputLimit` fails, and what it printed is dropped.
    static func run(_ executable: URL, _ arguments: [String]) async throws -> Output {
        let environment = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "TMPDIR"].contains($0.key) }
        let ran = try await ChildProcess.run(
            executable, arguments, environment: environment, keeping: outputLimit + 1, within: timeout)
        let command = ToolFailure.command(executable, arguments)
        guard ran.output.count <= outputLimit, ran.errors.count <= outputLimit else {
            return Output(
                standardOutput: Data(),
                failure: ToolFailure(
                    command: command, end: .exited(ran.status),
                    said: "it printed more than \(outputLimit >> 20) MiB, which OSMates does not read"))
        }
        return Output(
            standardOutput: ran.output,
            failure: ToolFailure(command: command, ran: ran, within: timeout, quotesOutput: false))
    }

    // The command's words, which may hold anything Tailscale printed, as text a person can read.
    static func words(_ failure: ToolFailure) -> String {
        GuestText.printable(failure.description)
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
        return Self.parsePort(output.standardOutput, port: port, name: name)
    }

    public func add(_ record: FunnelRecord) async throws(CloudProblem) {
        _ = try await funnelRun(["funnel", "--bg", "--yes", "--tcp=\(record.port)", "tcp://\(record.forward)"])
    }

    public func remove(_ record: FunnelRecord) async throws(CloudProblem) {
        _ = try await funnelRun(["serve", "--bg", "--yes", "--tcp=\(record.port)", "tcp://\(record.forward)"])
        _ = try await funnelRun(["serve", "--tcp=\(record.port)", "off"])
    }

    private func funnelRun(_ arguments: [String]) async throws(CloudProblem) -> Output {
        let output: Output
        do {
            output = try await run(arguments)
        } catch {
            throw .tailnet(error)
        }
        if let failure = output.failure {
            throw .funnel(Self.words(failure))
        }
        return output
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

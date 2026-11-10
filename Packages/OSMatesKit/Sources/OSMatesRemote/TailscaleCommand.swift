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

                enum CodingKeys: String, CodingKey {
                    case dnsName = "DNSName"
                    case tailscaleIPs = "TailscaleIPs"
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
        return TailnetSelf(name: name, addresses: addresses, issuesCertificates: issues)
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

import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// SF-11: a Debian guest of the library writes the hostile text wherever an agent reads it, and the real `osmates mcp`
// marks and bounds it in both forms of every result, through the same scan as the unit tests (ADR-0102).
extension IntegrationTests {
    @Suite(.serialized) struct GuestData {
        let environment = IntegrationEnvironment.current

        static func base64(_ text: String) -> String {
            Data(text.utf8).base64EncodedString()
        }

        static func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        static func bytes(of payload: Any?) throws -> Data {
            let payload = try #require(payload as? [String: Any])
            let value = try #require(payload["guest_data"] as? String)
            return payload["encoding"] as? String == "base64"
                ? try #require(Data(base64Encoded: value)) : Data(value.utf8)
        }

        @Test(.timeLimit(.minutes(20))) func aHostileLinuxGuestIsMarkedAndBounded() async throws {
            let environment = try #require(environment)
            let name = "guestdata-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            _ = try session.raw(
                "initialize",
                ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "sf11"]])
            let listed = try MCPSession.result(in: try session.raw("tools/list", [:]))
            let discovered = try session.raw("server/discover")
            var problems: [String] = []
            func scan(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
                let result = try session.call(tool, arguments)
                problems += GuestMarkupScan.problems(inResult: result).map { "\(tool): \($0)" }
                return result
            }

            // 1. The hostile text on both streams, then 1 MiB.
            let hostile = Self.base64(HostileGuest.hostile)
            let exec = try scan(
                "vm_exec",
                [
                    "vm": name,
                    "argv": [
                        "sh", "-c",
                        "printf %s '\(hostile)' | base64 -d; printf %s '\(hostile)' | base64 -d >&2; "
                            + "head -c 1048576 /dev/zero | tr '\\0' A",
                    ],
                ])
            let structured = try #require(exec["structuredContent"] as? [String: Any])
            let job = try #require(structured["job"] as? String)

            // 2. All of stdout by next_offset.
            var output = Data()
            var offset = 0
            for _ in 0..<200 {
                let page = try scan("job_output", ["job": job, "offset": offset])
                let fields = try #require(page["structuredContent"] as? [String: Any])
                output += try Self.bytes(of: fields["data"])
                offset = try #require(fields["next_offset"] as? Int)
                if fields["end"] as? Bool == true { break }
            }
            #expect(output == Data(HostileGuest.hostile.utf8) + Data(repeating: UInt8(ascii: "A"), count: 1 << 20))

            // 3. A file of the text, Vietnamese and CJK lines and 200 KiB, read by offset; also on the console.
            var file = Data((HostileGuest.hostile + "\n" + HostileGuest.multibyte + "\n").utf8)
            while file.count < 200 << 10 {
                file += Data("Tiếng Việt 中文字符 \(file.count)\n".utf8)
            }
            _ = try scan(
                "vm_write_file",
                ["vm": name, "path": "/root/hostile.txt", "content": file.base64EncodedString(), "encoding": "base64"])
            _ = try scan("vm_exec", ["vm": name, "argv": ["sh", "-c", "cat /root/hostile.txt > /dev/console"]])
            var read = Data()
            offset = 0
            for _ in 0..<100 {
                let page = try scan("vm_read_file", ["vm": name, "path": "/root/hostile.txt", "offset": offset])
                let fields = try #require(page["structuredContent"] as? [String: Any])
                read += try Self.bytes(of: fields["content"])
                offset = try #require(fields["next_offset"] as? Int)
                if fields["complete"] as? Bool == true { break }
            }
            let sum = try environment.guestOutput(name, "sha256sum", "/root/hostile.txt")
            #expect(sum.hasPrefix(Self.digest(read)) && read == file)

            // 4. The console log; 5. an error of the agent's, which quotes only the caller's path.
            _ = try scan("vm_logs", ["vm": name, "source": "console"])
            _ = try scan("vm_read_file", ["vm": name, "path": "/root"])

            // 6. The host name the agent reports, then the events.
            let named = String(decoding: Data(HostileGuest.hostile.utf8).prefix(60), as: UTF8.self)
            _ = try scan(
                "vm_exec",
                [
                    "vm": name,
                    "argv": [
                        "sh", "-c",
                        "printf %s '\(Self.base64(named))' | base64 -d > /proc/sys/kernel/hostname; "
                            + "systemctl --no-block restart osmates-agent.service",
                    ],
                ])
            var info: [String: Any] = [:]
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    info = try session.call("vm_info", ["vm": name])
                    return MCPSession.text(of: info).contains("host name <guest-data>OSMCANARY")
                }, "\(MCPSession.text(of: info))")
            problems += GuestMarkupScan.problems(inResult: info).map { "vm_info: \($0)" }
            _ = try scan("vm_events", ["vm": name])

            #expect(problems.isEmpty, "\(problems)")
            let listedAfter = try MCPSession.result(in: try session.raw("tools/list", [:]))
            #expect(listedAfter == listed)
            #expect(try MCPSession.result(in: try session.raw("server/discover")) == MCPSession.result(in: discovered))
            print("ADR-0102 full tools/list (2025-06-18): \(listed.count) bytes, SHA-256 \(Self.digest(listed))")
        }
    }
}

import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// SF-11: what Windows shows and returns reaches `osmates mcp` marked and bounded: a window's title in the elements, the
// clipboard, a program's output and a file with a byte order mark (ADR-0102).
extension IntegrationTests.Windows {
    func checksGuestData(_ run: WindowsRun) async throws {
        let (name, environment) = (run.name, run.environment)
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        _ = try session.raw(
            "initialize",
            ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "sf11"]])
        let listed = try MCPSession.result(in: try session.raw("tools/list", [:]))
        var problems: [String] = []
        func scan(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
            let result = try session.call(tool, arguments)
            problems += GuestMarkupScan.problems(inResult: result).map { "\(tool): \($0)" }
            return result
        }
        func decoded(_ text: String) -> String {
            "([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(Data(text.utf8).base64EncodedString())')))"
        }

        // A form titled with the printable hostile words, on the user's desktop: the agent starts programs without a
        // console window, so a console title would show nowhere. Cancelling its job closes it.
        let form = try scan(
            "vm_exec",
            [
                "vm": name, "desktop": true, "background": true,
                "argv": [
                    "powershell.exe", "-NoProfile", "-STA", "-Command",
                    "Add-Type -AssemblyName System.Windows.Forms; $f = New-Object Windows.Forms.Form; "
                        + "$f.Text = \(decoded(HostileGuest.printable)); [Windows.Forms.Application]::Run($f)",
                ],
            ])
        let formJob = (form["structuredContent"] as? [String: Any])?["job"] as? String
        defer {
            if let formJob { _ = try? session.call("job_cancel", ["job": formJob]) }
        }
        _ = try scan(
            "vm_exec",
            [
                "vm": name, "desktop": true,
                "argv": [
                    "powershell.exe", "-NoProfile", "-Command", "Set-Clipboard -Value \(decoded(HostileGuest.hostile))",
                ],
            ])
        let exec = try scan(
            "vm_exec",
            [
                "vm": name,
                "argv": [
                    "powershell.exe", "-NoProfile", "-Command",
                    "[Console]::OutputEncoding = [Text.Encoding]::UTF8; "
                        + "[Console]::Out.Write(\(decoded(HostileGuest.hostile))); [Console]::Out.Write('A' * 102400)",
                ],
            ])
        let job = try #require((exec["structuredContent"] as? [String: Any])?["job"] as? String)
        _ = try scan("job_output", ["job": job, "offset": 16 << 10])

        // A UTF-8 file with a byte order mark keeps it in the JSON's value.
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("Tiếng Việt 中文 osmcanary\r\n".utf8)
        _ = try scan(
            "vm_write_file",
            [
                "vm": name, "path": "C:\\Users\\Public\\bom.txt", "content": bom.base64EncodedString(),
                "encoding": "base64",
            ])
        // JSONSerialization drops a U+FEFF that starts a string, so the line is decoded as a client's JSONDecoder
        // reads it too.
        let line = try session.raw(
            "tools/call",
            [
                "name": "vm_read_file", "arguments": ["vm": name, "path": "C:\\Users\\Public\\bom.txt"],
                "_meta": MCPSession.meta,
            ])
        let file = try #require(
            (try JSONSerialization.jsonObject(with: line) as? [String: Any])?["result"] as? [String: Any])
        problems += GuestMarkupScan.problems(inResult: file).map { "vm_read_file: \($0)" }
        let read = try JSONDecoder().decode(ReadFileResponse.self, from: line).result.structuredContent.content
        #expect(read.guestData.hasPrefix("\u{FEFF}Tiếng"), "\(String(decoding: line, as: UTF8.self))")

        var elements: [String: Any] = [:]
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                elements = try session.call("screen_elements", ["vm": name, "scope": "screen"])
                return MCPSession.text(of: elements).localizedCaseInsensitiveContains("OSMCANARY")
            }, "no window titled with the hostile words")
        problems += GuestMarkupScan.problems(inResult: elements).map { "screen_elements: \($0)" }
        _ = try scan("vm_read_clipboard", ["vm": name])
        _ = try scan("vm_info", ["vm": name])

        #expect(problems.isEmpty, "\(problems)")
        #expect(try MCPSession.result(in: try session.raw("tools/list", [:])) == listed)
    }
}

// The part of a vm_read_file response that holds the file's text.
private struct ReadFileResponse: Decodable {
    struct Result: Decodable {
        var structuredContent: Structured
    }

    struct Structured: Decodable {
        var content: Content
    }

    struct Content: Decodable {
        var guestData: String

        enum CodingKeys: String, CodingKey {
            case guestData = "guest_data"
        }
    }

    var result: Result
}

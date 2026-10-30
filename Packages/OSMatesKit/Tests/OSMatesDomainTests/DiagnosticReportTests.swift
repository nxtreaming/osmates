import Foundation
import Testing

@testable import OSMatesDomain

// The canary of macOS's report formats on reports taken from macOS 27.0.1, anonymized: crash reports Apple documents,
// and the panic's and memory report's JSON and the resource report's header, which are a grey area (ADR-0100 point 5).
@Suite struct DiagnosticReportTests {
    static let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .gmt

    static func reduced(_ reduction: DiagnosticReport.Reduction) throws -> DiagnosticReport.Reduced {
        guard case .reduced(let reduced) = reduction else {
            Issue.record("\(reduction)")
            throw CancellationError()
        }
        return reduced
    }

    static func entry(_ reduced: DiagnosticReport.Reduced) throws -> DiagnosticsEntry {
        try reduced.entry(strings: { $0 }, text: { $0 })
    }

    static func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    static func ips(_ text: String) throws -> (header: [String: Any], body: [String: Any]) {
        let parts = text.split(separator: "\n", maxSplits: 1)
        return (try json(String(parts[0])), try json(String(parts[1])))
    }

    @Test func keepsAServiceInAWorkersCoalitionWhole() throws {
        let text = try DiagnosticsFixtures.text("user/com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        let reduced = try Self.reduced(DiagnosticReport.crash(text, hidesPersonalDetails: false, timeZone: Self.zone))
        let entry = try Self.entry(reduced)
        #expect(entry.path == "reports/crash-com.apple.Virtualization.VirtualMachine-2026-10-28-034812.ips")
        #expect(entry.part == .reports)
        let (header, body) = try Self.ips(entry.text)
        #expect(header["bug_type"] as? String == "309")
        #expect(body["coalitionName"] as? String == "com.osmates.OSMates.Worker")
        #expect((body["threads"] as? [Any])?.count == 12 && body["crashReporterKey"] != nil)
    }

    @Test func keepsAWorkersCrashByItsProcessAndDropsTheReporterKey() throws {
        let text = try DiagnosticsFixtures.text("user/OSMatesWorker-2026-10-27-221501.ips")
        let entry = try Self.entry(
            try Self.reduced(DiagnosticReport.crash(text, hidesPersonalDetails: true, timeZone: Self.zone)))
        #expect(entry.path == "reports/crash-OSMatesWorker-2026-10-27-221501.ips")
        let (_, body) = try Self.ips(entry.text)
        #expect(body["procName"] as? String == "OSMatesWorker" && body["crashReporterKey"] == nil)
    }

    @Test func leavesAnotherAppsCrash() throws {
        let text = try DiagnosticsFixtures.text("user/TextEdit-2026-10-27-120000.ips")
        guard case .notOurs = DiagnosticReport.crash(text, hidesPersonalDetails: true, timeZone: Self.zone) else {
            Issue.record("TextEdit's crash was taken")
            return
        }
    }

    @Test func callsABrokenReportAProblem() throws {
        let text = try DiagnosticsFixtures.text("user/OSMatesWorker-2026-10-27-221501.ips")
        guard
            case .problem = DiagnosticReport.crash(
                String(text.prefix(2000)), hidesPersonalDetails: true, timeZone: Self.zone)
        else {
            Issue.record("a truncated body parsed")
            return
        }
        guard case .problem = DiagnosticReport.panic("{\"timestamp\":\"x\"}\n{}", timeZone: Self.zone) else {
            Issue.record("a header without bug_type parsed")
            return
        }
    }

    static let resource = "system/OSMatesWorker_2026-10-25-093533_Example-Mac.cpu_resource.diag"

    @Test func keepsAWorkersResourceReportWithoutItsBetaIdentifier() throws {
        let text = try DiagnosticsFixtures.text(Self.resource)
        let kept = try Self.entry(
            try Self.reduced(DiagnosticReport.resource(text, hidesPersonalDetails: false, timeZone: Self.zone)))
        #expect(kept.text.contains("Beta Identifier:"))
        let hidden = try Self.entry(
            try Self.reduced(DiagnosticReport.resource(text, hidesPersonalDetails: true, timeZone: Self.zone)))
        #expect(hidden.path == "reports/resource-OSMatesWorker-2026-10-25-093255.txt")
        #expect(!hidden.text.contains("Beta Identifier:") && hidden.text.contains("Resource Coalition:"))
        #expect(!hidden.path.contains("Example-Mac"))
        #expect(hidden.cut == nil)
    }

    @Test func cutsALongResourceReportAtALineEnd() throws {
        var text = try DiagnosticsFixtures.text(Self.resource)
        while text.utf8.count < 2 << 20 {
            text += "\n  12 ???  frame of a long heaviest stack"
        }
        let entry = try Self.entry(
            try Self.reduced(DiagnosticReport.resource(text, hidesPersonalDetails: true, timeZone: Self.zone)))
        #expect(entry.cut != nil && entry.text.utf8.count <= (1 << 20) + 64)
        #expect(entry.text.hasSuffix("[cut: the report goes on past 1 MiB]"))
        #expect(entry.text.split(separator: "\n").dropLast().last?.hasSuffix("long heaviest stack") == true)
    }

    // The collector reads a resource report's first MiB: a head that ends inside a line keeps the lines before it.
    @Test func cutsTheHeadOfALongerResourceReport() throws {
        let text = try DiagnosticsFixtures.text(Self.resource) + "\n  12 ???  frame cut off by the rea"
        let entry = try Self.entry(
            try Self.reduced(
                DiagnosticReport.resource(text, goesOn: true, hidesPersonalDetails: true, timeZone: Self.zone)))
        #expect(entry.cut != nil && entry.text.hasSuffix("[cut: the report goes on past 1 MiB]"))
        #expect(!entry.text.contains("frame cut off"))
    }

    @Test func leavesAnotherAppsResourceReport() throws {
        let text = try DiagnosticsFixtures.text(Self.resource)
            .replacingOccurrences(of: "com.osmates.OSMates.Worker", with: "com.example.Editor")
        guard case .notOurs = DiagnosticReport.resource(text, hidesPersonalDetails: true, timeZone: Self.zone) else {
            Issue.record("another app's resource report was taken")
            return
        }
    }

    // osmatesd's report has no Identifier, and here a coalition by its number only.
    @Test func keepsOsmatesdsResourceReportByItsCodesigningID() throws {
        let text = try DiagnosticsFixtures.text(
            "system/osmatesd_2026-10-27-043514_Example-Mac.disk_writes_resource.diag")
        let entry = try Self.entry(
            try Self.reduced(DiagnosticReport.resource(text, hidesPersonalDetails: true, timeZone: Self.zone)))
        #expect(entry.path == "reports/resource-osmatesd-2026-10-27-040042.txt")
        #expect(entry.text.contains("Event:            disk writes"))
    }

    // Other .diag files macOS writes: a JSON report, and a reset counter with a JSON header.
    @Test func leavesDiagFilesThatAreNoResourceReports() {
        let reports = [
            #"{"timestamp":"2026-10-28 00:57:02.56 +0700","bug_type":"226","os_version":"macOS 27.0.1 (26A434)"}"#
                + "\n" + #"{"postTime":1793123822557,"events":[{"OATrust":2}]}"#,
            #"{"os_version":"macOS 27.0.1 (26A434)","bug_type":"115","timestamp":"2026-10-26 23:13:30.00 +0700"}"#
                + "\nIncident Identifier: 78388DEA-C4D3-48D1-AD8B-EBB3A8B20638\nDate: 2026-10-26 23:13:30.59 +0700"
                + "\nReset count: 1\nBoot failure count: 0\nBoot faults: wdog,r\n",
        ]
        for report in reports {
            guard case .notOurs = DiagnosticReport.resource(report, hidesPersonalDetails: true, timeZone: Self.zone)
            else {
                Issue.record("\(report.prefix(40)) was not left as another's")
                continue
            }
        }
    }

    @Test func callsOurResourceReportWithoutItsEventAProblem() throws {
        let text = try DiagnosticsFixtures.text(Self.resource).replacingOccurrences(of: "Event:", with: "Kind:")
        guard case .problem = DiagnosticReport.resource(text, hidesPersonalDetails: true, timeZone: Self.zone) else {
            Issue.record("a report of ours without Event: was not named")
            return
        }
    }

    @Test func reducesAPanicToOSMatesProcesses() throws {
        let text = try DiagnosticsFixtures.text("system/panic-full-2026-10-26-231329.0002.panic")
        let entry = try Self.entry(try Self.reduced(DiagnosticReport.panic(text, timeZone: Self.zone)))
        #expect(entry.path == "reports/panic-2026-10-26-231329.json" && entry.part == .panics)
        let object = try Self.json(entry.text)
        #expect((object["panicString"] as? String)?.hasPrefix("panic(cpu 1 caller") == true)
        #expect(object["memoryStatus"] != nil && object["binaryImages"] == nil && object["crashReporterKey"] == nil)
        let rows = try #require(object["processByPid"] as? [String: [String: Any]])
        #expect(rows.values.map { $0["procname"] as? String } == ["osmatesd"])
    }

    static let memory = "system/JetsamEvent-2026-10-23-172010.000.ips"

    @Test func reducesAMemoryReportToOSMatesRowsAndTheirCoalitions() throws {
        let text = try DiagnosticsFixtures.text(Self.memory)
        let entry = try Self.entry(try Self.reduced(DiagnosticReport.memory(text, timeZone: Self.zone)))
        #expect(entry.path == "reports/memory-2026-10-23-172010.json")
        let object = try Self.json(entry.text)
        #expect(object["memoryStatus"] != nil && object["largestProcess"] as? String == "OSMatesWorker")
        let names = try #require(object["processes"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        #expect(Set(names) == ["osmatesd", "OSMatesWorker"])
    }

    // The fixture with its rows changed; `change` gives a new largest process, or nil to keep it.
    static func memory(_ change: (inout [[String: Any]]) -> String?) throws -> String {
        let text = try DiagnosticsFixtures.text(Self.memory)
        let parts = text.split(separator: "\n", maxSplits: 1)
        var body = try json(String(parts[1]))
        var rows = try #require(body["processes"] as? [[String: Any]])
        if let largest = change(&rows) {
            body["largestProcess"] = largest
        }
        body["processes"] = rows
        let data = try JSONSerialization.data(withJSONObject: body)
        return String(parts[0]) + "\n" + String(decoding: data, as: UTF8.self)
    }

    @Test func keepsTheRowsOfAWorkersCoalition() throws {
        let text = try Self.memory { rows in
            rows.append([
                "name": "com.apple.Virtualization.VirtualMachine", "coalition": 54127, "rpages": 30248, "pid": 9,
            ])
            return nil
        }
        let object = try Self.json(
            try Self.entry(try Self.reduced(DiagnosticReport.memory(text, timeZone: Self.zone))).text)
        let names = try #require(object["processes"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        #expect(Set(names) == ["osmatesd", "OSMatesWorker", "com.apple.Virtualization.VirtualMachine"])
    }

    @Test func takesAReportWhereOneOfOursWasKilled() throws {
        let text = try Self.memory { rows in
            for index in rows.indices where rows[index]["name"] as? String == "osmatesd" {
                rows[index]["reason"] = "per-process-limit"
            }
            return "WindowServer"
        }
        let object = try Self.json(
            try Self.entry(try Self.reduced(DiagnosticReport.memory(text, timeZone: Self.zone))).text)
        #expect(object["largestProcess"] as? String == "WindowServer")
        let names = try #require(object["processes"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        #expect(!names.contains("WindowServer") && names.contains("osmatesd"))
    }

    // Another program's process can have the largest one's name; the largest is the row with the most pages.
    @Test func judgesTheLargestProcessByItsPages() throws {
        let text = try Self.memory { rows in
            rows.append(["name": "VirtualMachine", "coalition": 2734, "rpages": 9_000_000, "pid": 10])
            rows.append(["name": "VirtualMachine", "coalition": 54127, "rpages": 100, "pid": 11])
            return "VirtualMachine"
        }
        guard case .notOurs = DiagnosticReport.memory(text, timeZone: Self.zone) else {
            Issue.record("a report whose largest process is another program's was taken")
            return
        }
    }

    // The app started from a shell is in the shell's coalition, with other programs.
    @Test func leavesTheRowsOfTheAppsCoalition() throws {
        let text = try Self.memory { rows in
            rows.append(["name": "OSMates", "coalition": 863, "rpages": 900, "pid": 12])
            return nil
        }
        let object = try Self.json(
            try Self.entry(try Self.reduced(DiagnosticReport.memory(text, timeZone: Self.zone))).text)
        let names = try #require(object["processes"] as? [[String: Any]]).compactMap { $0["name"] as? String }
        #expect(names.contains("OSMates") && !names.contains("DockHelper"))
    }

    @Test func leavesAMemoryReportWithoutOSMates() throws {
        let text = try DiagnosticsFixtures.text(Self.memory)
            .replacingOccurrences(of: "OSMatesWorker", with: "swift-frontend")
            .replacingOccurrences(of: "\"osmatesd\"", with: "\"cfprefsd\"")
        guard case .notOurs = DiagnosticReport.memory(text, timeZone: Self.zone) else {
            Issue.record("a report without OSMates was taken")
            return
        }
    }
}

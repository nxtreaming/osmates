import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// The workspace's tools, the sandbox preset and what a diff's result carries (ADR-0082 point 13).
@Suite struct VirtualMachineToolboxWorkspaceTests {
    func tool(_ name: String) throws -> MCPTool {
        try #require(VirtualMachineToolbox.allTools.first { $0.name == name })
    }

    @Test func workspaceToolsAreCopiesForTheOperator() throws {
        for name in ["vm_workspace_push", "vm_workspace_diff"] {
            #expect(VirtualMachineToolbox.operations[name] == [.copy])
            #expect(VirtualMachineToolbox.allows(.operator, name) && VirtualMachineToolbox.allows(.full, name))
            #expect(!VirtualMachineToolbox.allows(.readOnly, name))
            #expect(ToolSchemaRules.violations(of: try tool(name)).isEmpty, "\(name)")
            #expect(try tool(name).supportsTasks)
        }
        #expect(try tool("vm_workspace_push").inputSchema["required"] == ["vm", "host_path"])
        #expect(try tool("vm_workspace_diff").inputSchema["required"] == ["vm"])
    }

    @Test func aCloneTakesThePresetAndNoWorkspace() throws {
        let clone = try tool("vm_clone")
        #expect(clone.inputSchema["properties"]?["preset"]?["enum"] == ["agent-sandbox"])
        #expect(clone.inputSchema["properties"]?["workspace"] == nil)
        let run = try tool("vm_run")
        #expect(run.inputSchema["properties"]?["workspace"]?["required"] == ["host_path"])
        #expect(ToolSchemaRules.violations(of: run).isEmpty && ToolSchemaRules.violations(of: clone).isEmpty)
    }

    // The report first, its paths marked, then what the budget leaves of the patch, marked as a block (ADR-0102).
    @Test func aResultCarriesTheReportAndWhatTheBudgetLeavesOfThePatch() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let patch = folder.appending(path: "a.patch")
        let bytes = Data(repeating: UInt8(ascii: "x"), count: 300 << 10)
        try bytes.write(to: patch)
        let report = WorkspaceReport(
            modified: 1, files: [WorkspaceReport.FileChange(path: ".mcp.json", change: .modified)],
            returnPaths: [WorkspaceReport.ReturnPath(path: ".mcp.json", group: .agents, change: .modified)])
        let result = VirtualMachineToolbox.render(
            .workspaceDiff(
                WorkspaceDiffResult(
                    patchPath: patch.path(percentEncoded: false), patchBytes: UInt64(bytes.count),
                    reportPath: folder.appending(path: "a.json").path(percentEncoded: false), report: report)),
            of: "vm")

        let texts = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }
        #expect(texts.first?.contains("agents: <guest-data>.mcp.json</guest-data> (modified)") == true)
        let inline = try #require(texts.last)
        #expect(inline.hasPrefix("<guest-data source=\"patch\" bytes=\"\(300 << 10)\" shown=\""))
        let shown = try #require(result.structuredContent?["patch"]?["shown"]?.intValue)
        #expect(shown < GuestMarkup.resultBudget && shown > GuestMarkup.resultBudget - 200)
        #expect(
            result.structuredContent?["report"]?["returnPaths"]?.arrayValue?.first?["path"]?["guest_data"]
                == ".mcp.json")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result.json))
        #expect(GuestMarkupScan.problems(inResult: json).isEmpty)
    }

    // Each list names at most 50 items, the rest counted, and the report's file has them all (ADR-0102).
    @Test func aReportNamesFiftyOfEachList() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "workspace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let diff = try GuestDataMarkingTests.hostileDiff(in: folder, returnPaths: 120, leftOut: 60)
        let result = VirtualMachineToolbox.render(.workspaceDiff(diff), of: "vm")

        let report = try #require(result.content.first.flatMap { if case .text(let text) = $0 { text } else { nil } })
        #expect(report.contains("120 return paths changed"))
        #expect(report.contains(" and 70 more") && report.contains(" and 10 more"))
        #expect(report.contains("Some paths are left out here; the report at \(diff.reportPath) has them all."))
        let structured = try #require(result.structuredContent?["report"])
        #expect(structured["returnPaths"]?.arrayValue?.count == VirtualMachineToolbox.reportItems)
        #expect(structured["leftOut"]?.arrayValue?.count == VirtualMachineToolbox.reportItems)
        #expect(structured["cut"] == true)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result.json))
        #expect(GuestMarkupScan.problems(inResult: json).isEmpty)
    }

    // A guest's names reach the person's terminal with escape sequences and bidi controls shown, not run.
    @Test func escapesWhatTheGuestNamed() {
        let report = WorkspaceReport(
            added: 1, files: [WorkspaceReport.FileChange(path: "a\u{1B}[2Kb", change: .added)],
            returnPaths: [WorkspaceReport.ReturnPath(path: ".mcp\u{202E}.json", group: .agents, change: .added)],
            links: [WorkspaceReport.Link(path: "l", target: "\u{1B}[1A\u{1B}[2Kx", change: .added)],
            executables: ["run\u{7}"], leftOut: [WorkspaceLeftOut(path: "p\u{1B}", reason: "why\u{2066}")],
            collisions: [WorkspaceReport.Collision(paths: ["A\u{1B}", "a\u{1B}"], by: .case)])
        let text = VirtualMachineToolbox.describe(
            WorkspaceDiffResult(patchPath: "/tmp/a.patch", patchBytes: 1, reportPath: "/tmp/a.json", report: report)
        ).description

        #expect(
            !text.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{7}" || $0 == "\u{202E}" || $0 == "\u{2066}" })
        #expect(text.contains("l -> \\u{1b}[1A\\u{1b}[2Kx") && text.contains(".mcp\\u{202e}.json"))
    }

    // OSMates' folder of diffs is in Application Support.
    @Test func quotesThePatchForTheShell() {
        let text = VirtualMachineToolbox.describe(
            WorkspaceDiffResult(
                patchPath: "/Users/dat/Library/Application Support/OSMates/Workspaces/it's/a.patch", patchBytes: 1,
                reportPath: "/Users/dat/a.json", report: WorkspaceReport())
        ).description

        #expect(
            text.hasSuffix(
                "git apply '/Users/dat/Library/Application Support/OSMates/Workspaces/it'\\''s/a.patch'"))
    }

    @Test func saysWhenTheGuestHasNotMountedASharesOrHearsNoEvents() {
        let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))
        let docs = SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs"))
        let machine = MachineConfiguration(
            name: "deb", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"), shares: [work, docs])
        let info = MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "deb", state: .running), configuration: machine,
            shares: [
                ShareStatus(
                    share: work, guestPath: "/mnt/osmates/work", eventsOff: "the guest reads the Mac's times late"),
                ShareStatus(share: docs, unmounted: "cannot mount the shares again while something uses /mnt/osmates"),
            ])
        #expect(
            VirtualMachineToolbox.describeShares(info).description
                == "Shares: work (/Users/dat/work), docs (/Users/dat/docs); the guest has not mounted docs (cannot "
                + "mount the shares again while something uses /mnt/osmates); the Mac's changes no longer reach the "
                + "guest's watchers (the guest reads the Mac's times late).")
    }
}

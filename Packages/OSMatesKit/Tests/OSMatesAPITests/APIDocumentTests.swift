import Foundation
import OSMatesAPI
import OSMatesApplication
import Testing

// What `osmates api-reference` prints (ADR-0130 point 10).
@Suite struct APIDocumentTests {
    static let cli = APIDocument.CLI(
        commands: [
            APIDocument.Command(command: "vm exec", form: .value, exitStatuses: ["program"]),
            APIDocument.Command(command: "audit show", form: .lines, exitStatuses: []),
        ],
        exitStatuses: [APIDocument.ExitStatusEntry(name: "success", from: 0, to: 0, meaning: "It worked.")],
        commonExitStatuses: ["success"], error: .object(["error": .object()]))
    static let mcp = APIDocument.MCP(tools: [], error: .object(), resources: [])

    @Test func theMajorIsTheVersionsFirstNumber() throws {
        #expect(try APIDocument(version: "0.1.0", cli: Self.cli, mcp: Self.mcp).major == 0)
        #expect(try APIDocument(version: "2.3.4", cli: Self.cli, mcp: Self.mcp).major == 2)
        for version in ["", "1.0", "1.0.0-beta.1", "v1.0.0", "1.-1.0"] {
            #expect(throws: APIDocument.Failure.notSemanticVersion(version)) {
                try APIDocument(version: version, cli: Self.cli, mcp: Self.mcp)
            }
        }
    }

    @Test func listsEveryCodeAndKindAndSortsTheCommands() throws {
        let document = try APIDocument(version: "0.1.0", cli: Self.cli, mcp: Self.mcp)
        #expect(document.errorCodes == ServiceError.EncodedCase.allCases.map(\.rawValue).sorted())
        #expect(document.errorCodes.contains("machineNotRunning") && document.errorCodes.contains("serviceUnreachable"))
        #expect(document.errorKinds == ["failed", "temporary", "wrongInput"])
        #expect(document.cli.commands.map(\.command) == ["audit show", "vm exec"])
    }

    @Test func aCommandWithoutJSONHasNoForm() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(
            decoding: try encoder.encode(
                APIDocument.Command(command: "vm copy", form: nil, exitStatuses: ["checkFailed"])),
            as: UTF8.self)
        #expect(text == #"{"command":"vm copy","exitStatuses":["checkFailed"]}"#)
    }

    @Test func aCommandCarriesItsOutputsAndTheToolsSortByName() throws {
        let command = APIDocument.Command(
            command: "vm exec", form: .value, output: .object(["exitCode": .integer]),
            alternative: APIDocument.Alternative(flag: "detach", output: .object(["id": .string])),
            exitStatuses: ["program"])
        let document = try APIDocument(
            version: "0.1.0",
            cli: APIDocument.CLI(
                commands: [command], exitStatuses: [], commonExitStatuses: [], error: .object(["error": .object()])),
            mcp: APIDocument.MCP(
                tools: [
                    APIDocument.Tool(name: "vm_list", output: .object()),
                    APIDocument.Tool(name: "vm_exec", output: nil),
                ],
                error: .object(), resources: []))
        #expect(document.mcp.tools.map(\.name) == ["vm_exec", "vm_list"])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(decoding: try encoder.encode(document.mcp.tools.first), as: UTF8.self)
        #expect(text == #"{"name":"vm_exec"}"#)
        #expect(document.cli.commands.first?.alternative?.flag == "detach")
    }
}

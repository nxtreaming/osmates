import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesInterface
import OSMatesMCP
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0104: the app, the command line and MCP show the same problem and suggestion; each adds only how it runs the
// actions.
@Suite struct SurfaceParityTests {
    static let errors: [ServiceError] = [
        .macOSMachineLimit(machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true),
        .insufficientSpace(needed: 20 << 30, available: 12 << 30, volume: "Macintosh HD", purpose: .start),
        .installationMediaRefused(creation: "win", file: "Win11_x64.iso", .setupDidNotStart("Not Found")),
        .networkUnavailable(
            machine: "dev",
            HostNetworkProblem(
                step: .startMachine, cause: .noAnswer(afterMilliseconds: 15_000),
                systemChange: HostSystemChange(
                    from: HostSystem(version: "27.0", build: "26A428"),
                    to: HostSystem(version: "27.0.1", build: "26A434")))),
        .hardwareModelUnsupported(machine: "mac3", installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)"),
        .rosettaNeededBySavedMemory(machine: "dev", availability: .notInstalled),
    ]

    @Test(arguments: errors) func everySurfaceSaysTheSameWords(_ error: ServiceError) throws {
        let explanation = error.explanation
        let problem = explanation.problem.description
        let suggestion = try #require(explanation.suggestion)

        let app = RecoverableFailure(title: "t", error: error, performing: LibraryEntry.libraryActions)
        let cli = CommandLineRecovery.lines(for: explanation)
        let mcp = MCPRecovery.result(explanation)
        guard case .text(let text)? = mcp.content.first else { throw TestFailure() }

        #expect(app.recoverySuggestion?.contains(problem) == true)
        #expect(app.recoverySuggestion?.contains(suggestion) == true)
        #expect(cli.prefix(2) == ["osmates: \(problem)", suggestion])
        #expect(text.hasPrefix("\(problem) \(suggestion)"))

        // Shortcuts: the same words, a guest's left out for Siri, and only choices that discard nothing (ADR-0180).
        let shortcut = ShortcutWords.failure(.explained(explanation, opensApp: false))
        let host = explanation.problem.rendered { _ in "" }
        #expect(shortcut.hasSuffix(suggestion))
        #expect(explanation.problem.quotesGuest ? !shortcut.contains(problem) : shortcut.contains(problem))
        #expect(host.split(separator: " ").allSatisfy { shortcut.contains($0) })
        let choices = MachineShortcuts.choices(in: explanation, retrying: [.start, .snapshotWithoutMemory])
        #expect(choices.allSatisfy(explanation.actions.contains))
    }
}

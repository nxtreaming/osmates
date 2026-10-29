import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP
import OSMatesPresentation
import Testing

// ADR-0106: Login Items, the one action only the app performs; the command line names the path, MCP asks the person.
@Suite struct RecoveryActionTests {
    let waiting = BackgroundServiceProblem.waitingForApproval.explanation

    @Test func openLoginItemsLetsTheServiceRunAndDiscardsNothing() throws {
        let action = RecoveryAction.openLoginItems
        #expect(action.purpose == "let OSMates' background service run")
        #expect(!action.isDestructive && action.discards == nil && action.machineName == nil)
        #expect(try JSONDecoder().decode(RecoveryAction.self, from: JSONEncoder().encode(action)) == action)
    }

    @Test func theCommandLineNamesWhereToTurnItOn() {
        #expect(
            CommandLineRecovery.lines(for: waiting) == [
                "osmates: macOS doesn't let OSMates' background service run.",
                "Turn on OSMates in System Settings > General > Login Items & Extensions.",
                "To let OSMates' background service run: turn on OSMates in System Settings > General > Login Items "
                    + "& Extensions.",
            ])
    }

    @Test func mcpAsksThePersonAndCallsNothing() throws {
        let result = MCPRecovery.result(waiting)
        guard case .text(let text)? = result.content.first else {
            Issue.record("no text")
            return
        }
        #expect(
            text.hasSuffix(
                "Ask the person to turn on OSMates in System Settings > General > Login Items & Extensions."))
        #expect(MCPRecovery.calls(for: .openLoginItems).calls.isEmpty)
        let action = try #require(result.structuredContent?["error"]?["actions"]?.arrayValue?.first)
        #expect(action["purpose"] == "let OSMates' background service run" && action["destructive"] == false)
        #expect(action["calls"]?.arrayValue?.isEmpty == true && action["needs"]?.arrayValue?.isEmpty == true)
    }

    // The library's alerts leave it to the registration's views.
    @Test func onlyTheRegistrationPerformsIt() {
        #expect(!LibraryEntry.libraryActions.contains(.openLoginItems))
    }
}

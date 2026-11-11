import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// session/state's usableMemory, a macOS guest's hw.memsize_usable (ADR-0177): bytes when it says them, nothing when it
// does not, and an agent that says it can use none breaks the protocol.
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientMemoryTests {
    // `usable` is the field's JSON, left out when nil.
    static func agent(_ usable: String?) throws -> ScriptedAgent {
        let field = usable.map { #", "usableMemory": \#($0)"# } ?? ""
        let json = Data(
            (#"{"graphical": true, "user": "dat", "loginScreen": false, "locked": null, "dialogs": []"# + field + "}")
                .utf8)
        return try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json))])
        }
    }

    @Test func readsTheGuestsUsableMemory() async throws {
        let client = try await Self.agent("1879048192").connect()
        #expect(
            try await client.sessionState()
                == GuestSessionState(isGraphical: true, user: "dat", usableMemory: 1_879_048_192))
        let silent = try await Self.agent(nil).connect()
        #expect(try await silent.sessionState().usableMemory == nil)
    }

    @Test(arguments: ["0", "-1", #""8 GB""#, "1.5"])
    func anAgentThatSaysNoneOrNoNumberBreaksTheProtocol(_ usable: String) async throws {
        let client = try await Self.agent(usable).connect()
        await #expect(throws: ServiceError.self) { try await client.sessionState() }
        #expect(!client.isConnected)
    }
}

import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// rosetta/register, `again` only after a restore; the guest's refusal is its words, cut as every message is (ADR-0134).
extension GuestAgentClientTests {
    @Test func registersRosetta() async throws {
        let requests = GuestAgentClientClipboardTests.Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            return .send([ScriptedAgent.result(id, ["byGuest": params["again"] != nil])])
        }
        let client = try await agent.connect()

        #expect(try await client.registerRosetta(again: false) == false)
        #expect(try await client.registerRosetta(again: true) == true)

        #expect(requests.methods == ["rosetta/register", "rosetta/register"])
        #expect(requests.all.map { String(decoding: $0.json, as: UTF8.self) } == ["{}", #"{"again":true}"#])
    }

    @Test func aRefusalIsTheGuestsWordsCut() async throws {
        let long = "the guest turned off its binfmt_misc entry rosetta " + String(repeating: "x", count: 4096)
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32007, message: long)])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.registerRosetta(again: false)
        } throws: { error in
            guard case .guestFeatureUnavailable(let reason) = error as? ServiceError else { return false }
            return reason.hasPrefix("the guest turned off") && reason.utf8.count <= GuestText.maximumLength
        }
        #expect(client.isConnected)
    }

    @Test func closesTheConnectionOnAnAnswerWithoutByGuest() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, ["registered": true])]) }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { try await client.registerRosetta(again: false) }
        #expect(!client.isConnected)
    }
}

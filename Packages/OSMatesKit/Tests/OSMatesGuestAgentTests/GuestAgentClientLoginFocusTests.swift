import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The guest is untrusted, so only login/focus's three values are kept (ADR-0145).
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientLoginFocusTests {
    func client(answering answer: @escaping @Sendable (Int) -> ScriptedAgent.Message) async throws -> any GuestAgent {
        let agent = try ScriptedAgent { id, method, _, _ in
            #expect(method == "login/focus")
            return .send([answer(id)])
        }
        return try await agent.connect()
    }

    @Test func sendsTheWaitInMilliseconds() async throws {
        let requests = GuestAgentClientClipboardTests.Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            return .send([ScriptedAgent.result(id, ["focus": "nothing"])])
        }
        let client = try await agent.connect()

        _ = try await client.loginFocus(waiting: .milliseconds(2500))

        #expect(requests.all.map { String(decoding: $0.json, as: UTF8.self) } == [#"{"waitMs":2500}"#])
    }

    @Test(arguments: LoginFocus.allCases)
    func readsEachValue(_ focus: LoginFocus) async throws {
        let client = try await client { ScriptedAgent.result($0, ["focus": focus.rawValue]) }
        #expect(try await client.loginFocus(waiting: .seconds(3)) == focus)
        #expect(client.isConnected)
    }

    @Test(arguments: ["PasswordBox", "password", ""])
    func closesTheConnectionOnAnUnknownValue(_ focus: String) async throws {
        let client = try await client { ScriptedAgent.result($0, ["focus": focus]) }

        let first = await #expect(throws: ServiceError.self) { try await client.loginFocus(waiting: .zero) }
        #expect(!client.isConnected)
        let again = await #expect(throws: ServiceError.self) { try await client.loginFocus(waiting: .zero) }
        #expect(again == first, "a later call says why the connection closed")
    }

    // -32007, as the Linux and macOS agents answer.
    @Test func elsewhereItIsAFeatureTheGuestLacks() async throws {
        let client = try await client {
            ScriptedAgent.error($0, code: -32007, message: "the agent reads the login screen in Windows guests only")
        }
        await #expect {
            _ = try await client.loginFocus(waiting: .seconds(3))
        } throws: { error in
            guard case .guestFeatureUnavailable = error as? ServiceError else { return false }
            return true
        }
        #expect(client.isConnected)
    }

    // -32003, while another read of the login screen runs.
    @Test func anotherReadIsABusyAgent() async throws {
        let client = try await client {
            ScriptedAgent.error($0, code: -32003, message: "another read of the login screen is running")
        }
        await #expect {
            _ = try await client.loginFocus(waiting: .seconds(3))
        } throws: { error in
            guard case .guestAgentBusy = error as? ServiceError else { return false }
            return true
        }
        #expect(client.isConnected)
    }
}

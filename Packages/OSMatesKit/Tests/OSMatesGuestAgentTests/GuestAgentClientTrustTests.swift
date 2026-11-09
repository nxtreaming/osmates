import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// trust/set: the authority's DER as the request's bytes, `approve` only when asked, and no bytes to remove it (ADR-0160).
extension GuestAgentClientTests {
    static let authority = Data([0x30, 0x03, 0x02, 0x01, 0x01])

    @Test func installsAndRemovesTheAuthority() async throws {
        let requests = GuestAgentClientClipboardTests.Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            let state = data.isEmpty ? "removed" : (params["approve"] != nil ? "trusted" : "awaitingApproval")
            return .send([ScriptedAgent.result(id, ["state": state])])
        }
        let client = try await agent.connect()

        #expect(try await client.setTrust(.install(authority: Self.authority, approve: false)) == .awaitingApproval)
        #expect(try await client.setTrust(.install(authority: Self.authority, approve: true)) == .trusted)
        #expect(try await client.setTrust(.remove) == .removed)

        #expect(requests.methods == ["trust/set", "trust/set", "trust/set"])
        #expect(requests.all.map { String(decoding: $0.json, as: UTF8.self) } == ["{}", #"{"approve":true}"#, "{}"])
        #expect(requests.all.map(\.data) == [Self.authority, Self.authority, Data()])
    }

    @Test func aGuestWithoutATrustToolIsUnavailable() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32007, message: "the guest has neither tool")])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.setTrust(.install(authority: Self.authority, approve: false))
        } throws: { error in
            guard case .guestFeatureUnavailable(let reason) = error as? ServiceError else { return false }
            return reason == "the guest has neither tool"
        }
        #expect(client.isConnected)
    }

    @Test func approvalNeedsSomeoneAtTheScreen() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32008, message: "no one is signed in at the screen")])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.setTrust(.install(authority: Self.authority, approve: true))
        } throws: { error in
            guard case .guestNotSignedIn = error as? ServiceError else { return false }
            return true
        }
    }

    // A state the request can't have, or none, is a broken agent.
    @Test func closesTheConnectionOnAnAnswerOutOfShape() async throws {
        for reply in [["state": "removed"], ["state": "maybe"], ["trusted": true]] as [[String: Any]] {
            let json = try JSONSerialization.data(withJSONObject: reply)
            let agent = try ScriptedAgent { id, _, _, _ in
                .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
            }
            let client = try await agent.connect()

            await #expect(throws: ServiceError.self) {
                try await client.setTrust(.install(authority: Self.authority, approve: false))
            }
            #expect(!client.isConnected, "\(reply)")
        }
    }
}

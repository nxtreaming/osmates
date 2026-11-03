import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The host keeps what it shows of the agent's names and errors short: cut, not refused (ADR-0102).
extension GuestAgentClientTests {
    @Test func cutsWhatGuestInfoNames() async throws {
        // Near the 1 MiB a message's JSON may take.
        let big = String(repeating: "h", count: (1 << 20) - (40 << 10))
        let small = String(repeating: "k", count: 4096)
        let addresses: [[String: Any]] =
            [
                ["interface": String(repeating: "i", count: 1000), "address": "10.0.0.2"],
                ["interface": "eth0", "address": "FE80::0001"], ["interface": "eth0", "address": "osmcanary"],
                ["interface": "eth0", "address": "fe80::1\u{0}osmcanary"],
                ["interface": "eth0", "address": "10.0.0.3\u{0}osmcanary"],
                ["interface": "eth0", "address": "+10.0.0.4"], ["interface": "eth0", "address": "10.0.0.-0"],
            ] + (1...100).map { ["interface": "eth\($0)", "address": "10.1.0.\($0)"] }
        let json = try JSONSerialization.data(withJSONObject: [
            "hostname": big, "operatingSystem": "Tiếng Việt " + small, "kernel": small, "addresses": addresses,
        ])
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, try! JSONSerialization.jsonObject(with: json))])
        }
        let client = try await agent.connect()

        let info = try await client.info()
        #expect(info.hostname.utf8.count == GuestInfo.maximumField)
        #expect(info.operatingSystem.utf8.count <= GuestInfo.maximumField && info.operatingSystem.hasPrefix("Tiếng"))
        #expect(info.kernel.utf8.count == GuestInfo.maximumField)
        #expect(info.addresses.count == GuestInfo.maximumAddresses)
        #expect(info.addresses.first?.interface.utf8.count == GuestInfo.maximumInterface)
        #expect(info.addresses.prefix(2).map(\.address) == ["10.0.0.2", "fe80::1"])
        #expect(info.addresses.dropFirst(2).first?.address == "10.1.0.1")
        #expect(!info.addresses.contains { $0.address.contains("osmcanary") })
    }

    @Test func cutsAnAgentsErrorMessage() async throws {
        let message = "osmcanary\u{1B}[2J" + String(repeating: "m", count: 900 << 10)
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32000, message: message)])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.info()
        } throws: { error in
            guard case .guestRequestFailed(let reason) = error as? ServiceError else { return false }
            return reason.utf8.count <= GuestText.maximumLength && reason.hasPrefix("osmcanary\\u{1b}[2J")
        }
    }

    @Test func cutsAHellosErrorMessage() async throws {
        let message = "osmcanary\u{202E}" + String(repeating: "m", count: 900 << 10)
        let agent = try ScriptedAgent(
            hello: ScriptedAgent.greeting(error: -32000, message: message, details: [:])
        ) { _, _, _, _ in .silence }

        await #expect {
            _ = try await agent.connection()
        } throws: { error in
            guard case .guestAgentUnavailable(let reason) = error as? ServiceError else { return false }
            return reason.utf8.count <= GuestText.maximumLength && reason.hasPrefix("osmcanary\\u{202e}")
        }
    }
}

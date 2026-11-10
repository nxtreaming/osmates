import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// bitlocker/status, bitlocker/suspend and bitlocker/resume: codes and counts in Microsoft's ranges, or the connection
// closes (ADR-0172).
extension GuestAgentClientTests {
    static var encrypted: [String: Any] { ["present": true, "conversion": 1, "protection": 1, "tpmProtector": true] }

    @Test func readsSuspendsAndResumesBitLocker() async throws {
        let requests = GuestAgentClientClipboardTests.Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            switch method {
            case "bitlocker/suspend": return .send([ScriptedAgent.result(id, ["result": "suspended", "reboots": 1])])
            default: return .send([ScriptedAgent.result(id, Self.encrypted)])
            }
        }
        let client = try await agent.connect()

        let status = BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: true)
        #expect(try await client.bitLocker(.status) == .status(status))
        #expect(try await client.bitLocker(.suspend(reboots: 1)) == .suspended(reboots: 1))
        #expect(try await client.bitLocker(.resume) == .status(status))

        #expect(requests.methods == ["bitlocker/status", "bitlocker/suspend", "bitlocker/resume"])
        #expect(requests.all.map { String(decoding: $0.json, as: UTF8.self) } == ["{}", #"{"reboots":1}"#, "{}"])
    }

    @Test func readsWhatNeedsNoSuspension() async throws {
        let answers: [[String: Any]] = [
            ["result": "notNeeded", "reason": "noTpmProtector"], ["result": "alreadySuspended", "reboots": 0],
            ["result": "notNeeded", "reason": "notPresent"],
        ]
        let next = Answers(answers)
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, next.take())]) }
        let client = try await agent.connect()

        #expect(try await client.bitLocker(.suspend(reboots: 1)) == .notNeeded(.noTPMProtector))
        #expect(try await client.bitLocker(.suspend(reboots: 1)) == .alreadySuspended(reboots: 0))
        #expect(try await client.bitLocker(.suspend(reboots: 1)) == .notNeeded(.notPresent))
    }

    @Test func aGuestWithoutBitLockerAnswersItAbsent() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["present": false, "conversion": 3])])
        }
        let client = try await agent.connect()

        #expect(try await client.bitLocker(.status) == .status(.absent))
    }

    @Test func aRefusedCallIsTheGuestsError() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: -32000, message: "Win32_EncryptableVolume.DisableKeyProtectors returned 0x80310030")
            ])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.bitLocker(.suspend(reboots: 1))
        } throws: { error in
            guard case .guestRequestFailed(let reason) = error as? ServiceError else { return false }
            return reason.contains("DisableKeyProtectors")
        }
        #expect(client.isConnected)
    }

    // Values Windows never gives, a count other than the one asked for, or an unknown reason: a broken agent.
    @Test func closesTheConnectionOnBitLockerOutOfShape() async throws {
        let replies: [(String, [String: Any])] = [
            ("status", ["present": true, "conversion": 6, "protection": 1, "tpmProtector": true]),
            ("status", ["present": true, "conversion": 1, "protection": 3, "tpmProtector": true]),
            ("status", ["present": true, "conversion": 1, "protection": 1, "tpmProtector": true, "suspendCount": 16]),
            ("status", ["present": true, "conversion": 1, "protection": 1, "tpmProtector": true, "suspendCount": -1]),
            ("status", ["present": true, "protection": 1]),
            ("suspend", ["result": "suspended", "reboots": 2]),
            ("suspend", ["result": "alreadySuspended", "reboots": 16]),
            ("suspend", ["result": "notNeeded", "reason": "maybe"]),
            ("suspend", ["result": "resumed"]),
        ]
        for (request, reply) in replies {
            let json = try JSONSerialization.data(withJSONObject: reply)
            let agent = try ScriptedAgent { id, _, _, _ in
                .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
            }
            let client = try await agent.connect()

            await #expect(throws: ServiceError.self, "\(reply)") {
                _ = try await client.bitLocker(request == "status" ? .status : .suspend(reboots: 1))
            }
            #expect(!client.isConnected, "\(reply)")
        }
    }
}

// Each call's answer in turn.
private final class Answers: @unchecked Sendable {
    // Read and taken under the lock only.
    private let lock = NSLock()
    private var answers: [[String: Any]]

    init(_ answers: [[String: Any]]) {
        self.answers = answers
    }

    func take() -> [String: Any] {
        lock.withLock { answers.isEmpty ? [:] : answers.removeFirst() }
    }
}

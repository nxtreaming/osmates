import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesGuestAgent

// host/next, host/answer and host/notice: a call out of shape closes the connection, as any reply does (ADR-0131).
extension GuestAgentClientTests {
    static var hostCall: [String: Any] {
        [
            "id": "0123456789abcdef0123456789abcdef", "action": "snapshot", "params": ["name": "t1", "memory": false],
            "caller": [
                "account": "root", "accountId": "0", "process": ["pid": 4120, "image": "tool"], "administrator": true,
            ],
        ]
    }

    static func broken(_ part: String) -> [String: Any] {
        let change: [String: Any] =
            switch part {
            case "id": ["id": "abc"]
            case "action": ["action": "shutdown"]
            case "name": ["params": ["name": String(repeating: "a", count: 101), "memory": false]]
            case "bidi": ["params": ["name": "a\u{202E}b", "memory": false]]
            default:
                [
                    "caller": [
                        "account": String(repeating: "a", count: 257), "accountId": "0",
                        "process": ["pid": 1, "image": ""], "administrator": true,
                    ]
                ]
            }
        return hostCall.merging(change) { _, new in new }
    }

    @Test func hostNextDecodesNoneAndACall() async throws {
        let calls = Locked(0)
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "host/next")
            #expect(params["waitMs"] as? Int == 10_000)
            let first = calls.withLock { count in
                count += 1
                return count == 1
            }
            return .send([ScriptedAgent.result(id, first ? [:] : ["call": Self.hostCall])])
        }
        let client = try await agent.connect()

        #expect(try await client.nextHostCall(waiting: .seconds(30)) == nil)
        let call = try #require(try await client.nextHostCall(waiting: .seconds(10)))
        #expect(call.id.rawValue == "0123456789abcdef0123456789abcdef")
        #expect(call.action == .snapshot(name: "t1", memory: false))
        #expect(call.caller.account == "root" && call.caller.process == "tool (4120)")
    }

    @Test(arguments: ["id", "action", "name", "bidi", "account"])
    func aHostCallOutOfShapeClosesTheConnection(_ part: String) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, ["call": Self.broken(part)])]) }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { _ = try await client.nextHostCall(waiting: .seconds(1)) }
        #expect(!client.isConnected)
    }

    @Test func hostAnswerAndNoticeEncodeAsSpecified() async throws {
        let sent = Locked<[(String, Data)]>([])
        let agent = try ScriptedAgent { id, method, params, _ in
            let json = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
            sent.withLock { $0.append((method, json)) }
            return .send([ScriptedAgent.result(id, method == "host/answer" ? ["delivered": true] : [:])])
        }
        let client = try await agent.connect()
        let snapshot = GuestSnapshotEntry(
            SnapshotRecord(
                id: UUID(uuidString: "6F1C0000-0000-0000-0000-000000000001")!, name: "t1",
                createdAt: Date(timeIntervalSince1970: 1_790_000_000), includesMemory: false,
                origin: .guest(account: "root"),
                hardware: MachineHardware(cpuCount: 1, memorySize: 1, diskSize: 1, display: nil)))

        #expect(
            try await client.answerHostCall(
                GuestHostCallID("0123456789abcdef0123456789abcdef")!,
                GuestHostAnswer(.done, "Took t1.", result: GuestHostResult(snapshot: snapshot))))
        let notice = GuestNotice(
            sequence: 3,
            revert: GuestNotice.Revert(
                snapshot: snapshot.id, name: "t1", takenAt: snapshot.takenAt, includesMemory: true,
                at: Date(timeIntervalSince1970: 1_790_000_900), by: .guest, booted: false))
        try await client.sendNotice(notice)

        let messages = sent.value
        #expect(messages.map(\.0) == ["host/answer", "host/notice"])
        let params = try messages.map { try #require(JSONSerialization.jsonObject(with: $0.1) as? [String: Any]) }
        let answer = try #require(params[0]["answer"] as? [String: Any])
        #expect(params[0]["id"] as? String == "0123456789abcdef0123456789abcdef")
        #expect(answer["status"] as? String == "done" && answer["message"] as? String == "Took t1.")
        let result = try #require(answer["result"] as? [String: Any])
        let entry = try #require(result["snapshot"] as? [String: Any])
        #expect(entry["id"] as? String == "6f1c0000-0000-0000-0000-000000000001")
        #expect((entry["takenAt"] as? String)?.hasPrefix("2026-") == true && entry["account"] as? String == "root")
        let wire = try #require(params[1]["notice"] as? [String: Any])
        #expect(wire["sequence"] as? Int == 3)
        let revert = try #require(wire["revert"] as? [String: Any])
        #expect(revert["booted"] as? Bool == false && revert["by"] as? String == "guest")
        #expect((wire["message"] as? String)?.hasPrefix("Reverted to t1 (6f1c…)") == true)
    }
}

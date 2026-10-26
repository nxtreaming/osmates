import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesGuestAgent

// share/mount and share/replay, with the guest untrusted (ADR-0082).
extension GuestAgentClientTests {
    @Test func mountsTheSharesAtTheMountPoint() async throws {
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "share/mount")
            #expect(params["generation"] as? String == "0123456789abcdef" && params["force"] as? Bool == true)
            #expect(params["names"] as? [String] == ["work", "tài liệu"])
            return .send([ScriptedAgent.result(id, ["root": "/mnt/osmates", "mounted": true, "remounted": true])])
        }
        let client = try await agent.connect()

        let mount = try await client.mountShares(
            generation: "0123456789abcdef", names: ["work", "tài liệu"], force: true)
        #expect(mount == ShareMount(root: "/mnt/osmates", mounted: true, remounted: true))
    }

    @Test(arguments: ["/mnt", "/etc", "/mnt/osmates/../x", "Z:"])
    func refusesAMountElsewhere(root: String) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["root": root, "mounted": true, "remounted": false])])
        }
        let client = try await agent.connect()
        await #expect(throws: ServiceError.self) {
            _ = try await client.mountShares(generation: "a", names: [], force: false)
        }
        #expect(!client.isConnected)
    }

    @Test func replaysAndRefusesMoreAnswersThanItems() async throws {
        let calls = Mutex(0)
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "share/replay")
            let items = params["items"] as? [[String: Any]]
            #expect(items?.first?["path"] as? String == "/mnt/osmates/work/a.c")
            #expect(items?.first?["seconds"] as? Int == 1_800_000_000 && items?.first?["readOnly"] as? Bool == false)
            let call = calls.withLock { calls in
                defer { calls += 1 }
                return calls
            }
            // The second answer counts three for one item, the third more than an Int holds in all.
            let (replayed, unchanged) = [(1, 0), (2, 1), (Int.max, 1)][min(call, 2)]
            return .send([
                ScriptedAgent.result(
                    id, ["replayed": replayed, "unchanged": unchanged, "failed": [Any](), "fresh": true])
            ])
        }
        let client = try await agent.connect()
        let item = ShareReplay(path: "/mnt/osmates/work/a.c", seconds: 1_800_000_000, nanoseconds: 5)

        #expect(try await client.replayShareChanges([item]) == ShareReplayResult(replayed: 1, unchanged: 0))
        await #expect(throws: ServiceError.self) { _ = try await client.replayShareChanges([item]) }
        await #expect(throws: ServiceError.self) { _ = try await client.replayShareChanges([item]) }
    }
}

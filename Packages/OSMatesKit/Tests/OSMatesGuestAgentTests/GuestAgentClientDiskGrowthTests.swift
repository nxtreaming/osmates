import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesGuestAgent

// disk/grow, whose sizes are the guest's word and whose reason is shown as the guest's (ADR-0088).
extension GuestAgentClientTests {
    @Test func growsTheSystemVolume() async throws {
        let agent = try ScriptedAgent { id, method, params, _ in
            #expect(method == "disk/grow")
            #expect(params["diskSize"] as? Int == 72 << 30)
            return .send([
                ScriptedAgent.result(
                    id,
                    [
                        "result": "grown", "diskSize": 72 << 30, "volume": "C:", "partitionSize": 70 << 30,
                        "volumeSize": 70 << 30, "volumeFree": 31 << 30, "spaceAfter": 1 << 20,
                        "recovery": ["size": 894_435_328, "enabled": true],
                    ])
            ])
        }
        let client = try await agent.connect()

        let growth = try await client.growDisk(to: 72 << 30)

        #expect(
            growth
                == GuestDiskGrowth(
                    result: .grown, diskSize: 72 << 30, volume: "C:", partitionSize: 70 << 30,
                    volumeSize: 70 << 30, volumeFree: 31 << 30, spaceAfter: 1 << 20,
                    recovery: GuestDiskGrowth.Recovery(size: 894_435_328, enabled: true)))
        #expect(GuestAgentClient.growDeadline == .seconds(600))
    }

    // The guest's tools take minutes: disk/grow has its own deadline, past the channel's reply timeout.
    @Test func waitsForTheGrowthPastTheReplyTimeout() async throws {
        let answer = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, method, _, _ in
            guard method == "disk/grow" else { return .silence }
            return .held(
                ScriptedAgent.result(
                    id,
                    [
                        "result": "already-fills", "diskSize": 72 << 30, "volume": "/", "partitionSize": 72 << 30,
                        "volumeSize": 71 << 30, "volumeFree": 60 << 30, "spaceAfter": 0,
                    ]),
                until: answer)
        }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(200), clock: clock)

        let growing = Task { try await client.growDisk(to: 72 << 30) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(600))
        #expect(clock.sleepers == 1, "still waiting past the reply timeout")
        answer.signal()
        let growth = try await value(of: growing)

        #expect(growth.result == .alreadyFills && growth.volumeSize == 71 << 30)
        #expect(client.isConnected)
    }

    @Test func cutsTheGuestsReasonAndVolume() async throws {
        let reason = "growpart exited with 2:\u{1B}[31m" + String(repeating: "x", count: 10_000)
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id,
                    [
                        "result": "tool-failed", "reason": reason, "diskSize": 0,
                        "volume": String(repeating: "/", count: 200),
                        "partitionSize": 0, "volumeSize": 0, "volumeFree": 0, "spaceAfter": 0,
                    ])
            ])
        }
        let client = try await agent.connect()

        let growth = try await client.growDisk(to: 72 << 30)

        #expect(growth.result == .toolFailed)
        let shown = try #require(growth.reason)
        #expect(shown.count == GuestDiskGrowth.maximumReason)
        #expect(shown.hasPrefix("growpart exited with 2: [31m") && !GuestText.hasControlCharacters(shown))
        #expect(growth.volume.count == GuestDiskGrowth.maximumVolume)
    }

    @Test func refusesAnUnknownResult() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.result(
                    id,
                    [
                        "result": "shrunk", "diskSize": 0, "volume": "/", "partitionSize": 0, "volumeSize": 0,
                        "volumeFree": 0, "spaceAfter": 0,
                    ])
            ])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { _ = try await client.growDisk(to: 72 << 30) }
        #expect(!client.isConnected)
    }
}

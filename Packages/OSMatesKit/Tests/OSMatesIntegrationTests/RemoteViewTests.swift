import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// This Mac paired with itself through the Debug helper's second identity, as RemotePairing pairs it, and a view of one
// of its machines played by `osmates remote view-driver`, a Debug build's stand-in for the remote window (ADR-0174).
// Runs only while osmates-remoted is down, This Network is off and nothing is paired; puts back what it changed.
extension IntegrationTests {
    @Suite(.serialized) struct RemoteView {
        let environment = IntegrationEnvironment.current
        let pairing = RemotePairing()

        // What the driver prints: what came on the view and what of its input was done.
        struct Report: Decodable {
            var streams: [ViewPixels]
            var frames: Int
            var keyFrames: Int
            var epochs: [UInt32]
            var displays: [ViewPixels]
            var modes: [ViewPixels]
            var firstFrameMilliseconds: Int?
            var held: [String]
            var resumed: Int
            var marks: Int
            var inputSent: Int
            var inputDone: UInt64
            var leases: [String]
            var ended: String?
            var bytes: Int
            var signIns: [String]
        }

        func drive(
            _ environment: IntegrationEnvironment, mac: String, machine: String, seconds: Int, steps: [String] = []
        ) throws -> Report {
            let output = try IntegrationEnvironment.run(
                environment.cli,
                ["remote", "view-driver", mac, machine, "--seconds", String(seconds)]
                    + steps.flatMap { ["--step", $0] },
                timeout: .seconds(seconds + 60))
            return try JSONDecoder().decode(Report.self, from: Data(output.utf8))
        }

        // A headless Linux machine with a display shows its text console, read from /dev/fb0 in the guest with no
        // window opened on this Mac; its view starts held until the agent answers, then resumes with a key frame of
        // the display's size; typed text is done in order, and the trail has the view's start and end by the Mac.
        @Test(.timeLimit(.minutes(20))) func aPairedMacViewsAndTypesOnALinuxConsoleWithTheWindowNeverOpened()
            async throws
        {
            let environment = try #require(environment)
            let prior = try await pairing.networkOn(environment)
            defer { pairing.restore(environment, prior) }
            try await pairing.pair(environment)
            let devices = try pairing.devices(environment)
            let host = try #require(devices.reached.first, "the other side reaches this Mac")
            let device = try #require(devices.paired.first)

            let name = "view-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1024x768")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let since = Date.now

            let report = try drive(
                environment, mac: host.name, machine: name, seconds: 20,
                steps: ["wait:2000", "type:osmates", "key:return", "wait:2000", "key:return"])

            #expect(report.frames > 0 && report.keyFrames >= 1, "\(report)")
            #expect(report.streams.first.map { $0.width > 0 } == true, "\(report)")
            #expect(report.displays.first == ViewPixels(width: 1024, height: 768), "\(report)")
            #expect(report.modes.first == ViewPixels(width: 1024, height: 768), "the console's own mode: \(report)")
            #expect(report.firstFrameMilliseconds.map { $0 < 10_000 } == true, "\(report)")
            #expect(report.inputSent > 0 && report.inputDone == UInt64(report.inputSent), "\(report)")
            #expect(report.marks >= 40, "a mark every 250 ms: \(report)")
            #expect(report.ended == nil, "the driver closed it: \(report)")
            #expect(!report.held.contains("agentTooOld"), "\(report)")

            let views = try environment.auditRecords(since: since).filter { record in
                record.detail["route"] == AuditValue("/v1/view") && record.by?.session == device.id.rawValue
            }
            #expect(views.count >= 2, "the view's start and end by the Mac: \(views.map(\.detail))")
            #expect(views.contains { $0.detail["end"] == AuditValue("closed") }, "\(views.map(\.detail))")
        }

        // A click in the view is the person's: it pauses the agent that drives the machine, as the window's does, and the
        // trail records the person's take-over (ADR-0085).
        @Test(.timeLimit(.minutes(20))) func aViewsClickPausesTheDrivingAgentsLease() async throws {
            let environment = try #require(environment)
            let prior = try await pairing.networkOn(environment)
            defer { pairing.restore(environment, prior) }
            try await pairing.pair(environment)
            let host = try #require(try pairing.devices(environment).reached.first)
            let name = "take-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--display", "1024x768")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let keys: [String: Any] = ["vm": name, "actions": [["action": "key", "text": "shift"]]]
            #expect(try session.call("input_actions", keys)["isError"] == nil, "the agent drives")

            let report = try drive(
                environment, mac: host.name, machine: name, seconds: 10, steps: ["wait:1000", "click:500,400"])

            #expect(report.leases.first == "driving" && report.leases.contains("paused"), "\(report)")
            let refused = try session.call("input_actions", keys)
            #expect(MCPSession.text(of: refused).contains("took control"), "\(MCPSession.text(of: refused))")
        }

        // At most 2 views of a machine; a third is refused with the reason, and the first two run on.
        @Test(.timeLimit(.minutes(20))) func aThirdViewOfAMachineIsRefused() async throws {
            let environment = try #require(environment)
            let prior = try await pairing.networkOn(environment)
            defer { pairing.restore(environment, prior) }
            try await pairing.pair(environment)
            let host = try #require(try pairing.devices(environment).reached.first)
            let name = "views-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--display", "1024x768")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--no-window", "--wait", "agent")

            let environmentCopy = environment
            let hostName = host.name
            let first = Task.detached { try drive(environmentCopy, mac: hostName, machine: name, seconds: 15) }
            let second = Task.detached { try drive(environmentCopy, mac: hostName, machine: name, seconds: 15) }
            try await Task.sleep(for: .seconds(5))
            #expect(throws: CommandFailure.self) {
                _ = try drive(environment, mac: host.name, machine: name, seconds: 3)
            }
            #expect(try await first.value.frames > 0)
            #expect(try await second.value.frames > 0)
        }
    }
}

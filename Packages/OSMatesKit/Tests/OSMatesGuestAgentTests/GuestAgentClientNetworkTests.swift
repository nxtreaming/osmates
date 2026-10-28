import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// network/check and the guest's time in guest/info, both checked as any reply of an untrusted guest is (ADR-0078).
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientNetworkTests {
    static let targets = ["8.8.8.8:53", "192.168.1.1:53"]

    // The reply travels as JSON, which the scripted agent's closure may hold.
    func client(replying reply: [String: Any]) async throws -> any GuestAgent {
        let json = try JSONSerialization.data(withJSONObject: reply)
        let agent = try ScriptedAgent { id, method, params, _ in
            if method == "network/check" {
                #expect(params["targets"] as? [String] == Self.targets)
                #expect(params["timeoutMs"] as? Int == 3000)
                #expect(params["lookup"] as? Bool == true)
            }
            return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
        }
        return try await agent.connect()
    }

    @Test func checksTheNetworkAndReadsTheOutcomes() async throws {
        let client = try await client(replying: [
            "results": [
                ["target": "8.8.8.8:53", "outcome": "connected"],
                ["target": "192.168.1.1:53", "outcome": "unreachable", "error": "No route to host"],
            ],
            "lookups": [
                ["server": "192.168.64.1", "outcome": "answered", "rcode": 0],
                ["server": "FD00::0001", "outcome": "timedOut"],
            ],
        ])
        let check = try await client.checkNetwork(Self.targets, lookup: true, timeout: .seconds(3))
        #expect(
            check
                == NetworkCheck(
                    probes: [
                        NetworkProbe(target: "8.8.8.8:53", outcome: .connected),
                        NetworkProbe(target: "192.168.1.1:53", outcome: .unreachable, error: "No route to host"),
                    ],
                    lookups: [
                        NameLookup(server: "192.168.64.1", outcome: .answered, rcode: 0),
                        NameLookup(server: "fd00::1", outcome: .timedOut),
                    ]))
    }

    static var violations: [String: [String: Any]] {
        [
            "a target not asked": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"], ["target": "1.1.1.1:53", "outcome": "connected"],
                ], "lookups": [],
            ],
            "results out of order": [
                "results": [
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                    ["target": "8.8.8.8:53", "outcome": "connected"],
                ], "lookups": [],
            ],
            "more results": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"],
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                ], "lookups": [],
            ],
            "more than three lookups": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"],
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                ],
                "lookups": Array(repeating: ["server": "10.0.0.1", "outcome": "answered", "rcode": 0], count: 4),
            ],
            "a server that is not an address": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"],
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                ],
                "lookups": [["server": "dns.example", "outcome": "answered", "rcode": 0]],
            ],
            "a server with words after a NUL": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"],
                    ["target": "192.168.1.1:53", "outcome": "connected"],
                ],
                "lookups": [["server": "8.8.8.8\u{0}osmcanary", "outcome": "timedOut"]],
            ],
            "an unknown outcome": [
                "results": [
                    ["target": "8.8.8.8:53", "outcome": "connected"], ["target": "192.168.1.1:53", "outcome": "maybe"],
                ], "lookups": [],
            ],
        ]
    }

    @Test(arguments: violations.keys.sorted())
    func refusesAReplyThatDoesNotFit(_ violation: String) async throws {
        let client = try await client(replying: try #require(Self.violations[violation]))
        await #expect(throws: ServiceError.self) {
            try await client.checkNetwork(Self.targets, lookup: true, timeout: .seconds(3))
        }
        #expect(!client.isConnected, "\(violation)")
    }

    func info(time: [String: Any]?) -> [String: Any] {
        var info: [String: Any] = [
            "hostname": "fake", "operatingSystem": "Fake Linux", "kernel": "6.12",
            "addresses": [["interface": "eth0", "address": "192.168.64.2"]],
        ]
        info["time"] = time
        return info
    }

    @Test func readsTheGuestsTime() async throws {
        let now = Date.now.timeIntervalSince1970.rounded(.down)
        let client = try await client(replying: info(time: ["seconds": Int(now), "nanoseconds": 500_000_000]))
        let read = try await client.info()
        #expect(read.time == Date(timeIntervalSince1970: now + 0.5))
    }

    @Test(arguments: ["nanoseconds of a second or more", "a time 101 years off"])
    func refusesATimeThatIsNotOne(_ violation: String) async throws {
        let now = Int(Date.now.timeIntervalSince1970)
        let time: [String: Any] =
            violation == "a time 101 years off"
            ? ["seconds": now + 101 * 366 * 86_400, "nanoseconds": 0]
            : ["seconds": now, "nanoseconds": 1_000_000_000]
        let client = try await client(replying: info(time: time))
        await #expect(throws: ServiceError.self) { try await client.info() }
        #expect(!client.isConnected)
    }
}

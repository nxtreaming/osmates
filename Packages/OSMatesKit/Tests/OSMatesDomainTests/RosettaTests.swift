import Foundation
import OSMatesDomain
import Testing

// ADR-0134: what OSMates says of Rosetta for Linux.
@Suite struct RosettaTests {
    // macOS 27 has Rosetta for Linux with the system: no note names an install step.
    @Test func namesWhyAStartHasNoRosetta() {
        #expect(RosettaAvailability.installed.reason == nil && RosettaAvailability.installed.startNote == nil)
        #expect(
            RosettaAvailability.notInstalled.startNote
                == "Started without Rosetta: Rosetta for Linux isn't installed on this Mac.")
        #expect(
            RosettaAvailability.notSupported.startNote
                == "Started without Rosetta: this Mac doesn't support Rosetta for Linux.")
    }

    @Test func statusRoundTripsWithTheGuestsAnswer() throws {
        let status = RosettaStatus(
            on: true, availability: .installed, inThisRun: true, guest: .failed(reason: "no virtiofs"))
        let data = try JSONEncoder().encode(status)
        #expect(try JSONDecoder().decode(RosettaStatus.self, from: data) == status)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let guest = try #require(object["guest"] as? [String: Any])
        #expect((guest["failed"] as? [String: Any])?["reason"] as? String == "no virtiofs")

        let suspended = RosettaStatus(on: false, availability: .notInstalled, saved: true)
        #expect(try JSONDecoder().decode(RosettaStatus.self, from: JSONEncoder().encode(suspended)) == suspended)
    }
}

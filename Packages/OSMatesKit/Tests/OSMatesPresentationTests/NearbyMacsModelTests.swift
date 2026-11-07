import OSMatesPresentation
import OSMatesTesting
import Testing

// Connect to a Mac... lists the Macs the local network announces while it shows, and browses no longer (ADR-0151 point 10).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NearbyMacsModelTests {
    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func listsWhatIsAnnouncedWhileItFollows() async throws {
        let nearby = FakeNearbyMacs()
        let model = NearbyMacsModel(nearby: nearby)
        let following = Task { await model.follow() }
        try await eventually { nearby.browsing }
        nearby.announce(["Studio", "Laptop"])
        try await eventually { model.names == ["Studio", "Laptop"] }
        following.cancel()
        await following.value
        #expect(!nearby.browsing)
    }
}

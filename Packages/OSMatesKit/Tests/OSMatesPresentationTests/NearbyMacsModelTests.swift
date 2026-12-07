import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Connect to a Mac... lists the Macs the local network announces while it shows, and browses no longer (ADR-0151 point 10).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NearbyMacsModelTests {
    @Test func listsWhatIsAnnouncedWhileItFollows() async throws {
        let nearby = FakeNearbyMacs()
        let model = NearbyMacsModel(nearby: nearby)
        let following = Task { await model.follow() }
        try await eventually(timeout: .seconds(10)) { nearby.browsing }
        nearby.announce(["Studio", "Laptop"])
        try await eventually(timeout: .seconds(10)) { model.names == ["Studio", "Laptop"] }
        following.cancel()
        await following.value
        #expect(!nearby.browsing)
    }

    @Test func saysWhenMacOSKeepsOSMatesOffTheLocalNetworkUntilItAllowsIt() async throws {
        let nearby = FakeNearbyMacs()
        let model = NearbyMacsModel(nearby: nearby)
        let following = Task { await model.follow() }
        try await eventually(timeout: .seconds(10)) { nearby.browsing }
        nearby.announce(["Studio"])
        try await eventually(timeout: .seconds(10)) { model.names == ["Studio"] }
        nearby.denyLocalNetwork()
        try await eventually(timeout: .seconds(10)) { model.isLocalNetworkDenied && model.names.isEmpty }
        nearby.announce([])
        try await eventually(timeout: .seconds(10)) { !model.isLocalNetworkDenied }
        following.cancel()
        await following.value
    }
}

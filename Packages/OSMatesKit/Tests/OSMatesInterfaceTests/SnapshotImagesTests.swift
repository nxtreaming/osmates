import Foundation
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesInterface

// The inspector shows the chosen snapshot's screen, never one asked for before it (ADR-0155 point 10).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SnapshotImagesTests {
    // The person chose another snapshot, whose image was cached, while the first one's screen loaded.
    @Test func aLoadForAnEarlierSelectionEndsWithoutAnImage() async throws {
        let fixture = try await SnapshotsFixture()
        let model = SnapshotsModel(
            machine: fixture.machine.id, service: fixture.supervisor, jobs: fixture.jobs, files: FakeHostFileSystem(),
            quickLookFolder: URL(filePath: "/tmp/Snapshot Screens"))
        try #require(await model.load())
        let shown = model.snapshots.filter(\.hasScreen).map(\.id)
        try #require(shown.count >= 2)
        let images = SnapshotImages()
        #expect(try await images.load(shown[1], from: model) != nil)
        await fixture.store.holdScreens()

        let loading = Task { try await images.load(shown[0], from: model) != nil }
        let deadline = ContinuousClock.now + .seconds(30)
        while await fixture.store.heldScreenCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await fixture.store.heldScreenCount == 1)
        loading.cancel()
        await fixture.store.releaseScreens()

        await #expect(throws: CancellationError.self) { try await loading.value }
        #expect(images.image(of: shown[0]) == nil)
        // NSCache drops images under memory pressure, after which the inspector loads the chosen one again.
        #expect(try await images.load(shown[1], from: model) != nil)
    }
}

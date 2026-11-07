import Foundation
import OSMatesInterface
import OSMatesPresentation
import Testing

// Activity's table over the screenshots' trail (design 11.2).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ActivityTableTests {
    // No row changed, yet every Time cell and row label reads against the new day.
    @Test func aNewDayReloadsEveryRowsTime() async throws {
        let fixtures = try await AgentsFixtures.activity()
        let model = fixtures.model
        let shown = ActivityTable.rows(of: model.listing)
        let index = try #require(model.rows.firstIndex { $0.tool?.name == "vm_exec" })
        #expect(!shown.cell(index, "time").text.hasPrefix("Yesterday"))
        fixtures.today.withLock { $0 = $0.addingTimeInterval(24 * 3600) }
        model.dayChanged()
        await model.waitForRows()
        let next = ActivityTable.rows(of: model.listing)
        #expect(next.generation != shown.generation)
        #expect(next.changed?.after == shown.generation)
        #expect(next.changed?.rows == IndexSet(model.rows.indices))
        #expect(next.cell(index, "time").text.hasPrefix("Yesterday"))
        #expect(next.label(index).hasPrefix("Yesterday"))
    }
}

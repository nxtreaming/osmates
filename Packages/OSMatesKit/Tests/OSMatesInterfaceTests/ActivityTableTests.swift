import AppKit
import Foundation
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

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
        #expect(next.change?.after == shown.generation)
        #expect(next.change?.1 == .contents(IndexSet(model.rows.indices)))
        #expect(next.cell(index, "time").text.hasPrefix("Yesterday"))
        #expect(next.label(index).hasPrefix("Yesterday"))
    }

    // The section a person left gives its table, rows and all, to the next section of the same model, and to no other.
    @Test func aSectionShownAgainTakesTheTableTheLastOneOfItsModelLeft() async throws {
        let first = try await AgentsFixtures.activity()
        let other = try await AgentsFixtures.activity()
        let stage = Stage()
        let host = NSHostingView(rootView: StageView(stage: stage, first: first.model, other: other.model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func table() -> NSTableView? {
            host.layoutSubtreeIfNeeded()
            return Self.table(in: host)
        }

        let shown = try #require(table())
        #expect(shown.numberOfRows == first.model.rows.count)
        stage.isShown = false
        #expect(table() == nil)
        stage.isShown = true
        #expect(table() === shown)
        #expect(shown.numberOfRows == first.model.rows.count)
        stage.isShown = false
        _ = table()
        stage.showsOther = true
        stage.isShown = true
        #expect(try #require(table()) !== shown)
    }

    static func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { table(in: $0) }.first
    }
}

@MainActor
@Observable
private final class Stage {
    var isShown = true
    var showsOther = false
}

private struct StageView: View {
    let stage: Stage
    let first: ActivityModel
    let other: ActivityModel

    var body: some View {
        if stage.isShown {
            let model = stage.showsOther ? other : first
            ActivityTable(
                listing: model.listing, selection: .constant(nil), sort: .constant(.newestFirst), rowShown: { _ in },
                showSession: { _ in }, showMachine: { _ in }, model: model)
        }
    }
}

import AppKit
import OSMatesExpectations
import OSMatesInterface
import OSMatesPresentation
import SwiftUI
import Testing

// Finish Updating's sheet at its ideal and smallest sizes and the library's pending view in its window's sizes, while an
// update waits, drains and fails, and where it ends.
@MainActor
@Suite(.serialized)
struct FinishUpdatingLayoutTests {
    static let sheet = [FinishUpdatingView.idealSize, FinishUpdatingView.minimumSize]
    // The library window's default size and a narrow one.
    static let library = [CGSize(width: 1040, height: 700), CGSize(width: 640, height: 520)]

    @Test func eachTableFitsWhileTheUpdateFinishesAndFails() async throws {
        let fixture = OnboardingFixtures.Update()
        let model = fixture.model()
        await model.check()
        try #require(model.rows.count == 4)
        try await Self.expectContained(fixture.sheet(model), sizes: Self.sheet)
        try await Self.expectContained(fixture.pending(model), sizes: Self.library)

        let finishing = Task { await model.finish() }
        try await eventually(timeout: .seconds(5)) { model.rows.first?.step == .suspending }
        try await Self.expectContained(fixture.pending(model), sizes: Self.library)
        fixture.failTheDrain()
        await finishing.value
        try #require(model.failure != nil)
        try await Self.expectContained(fixture.sheet(model), sizes: Self.sheet)
        try await Self.expectContained(fixture.pending(model), sizes: Self.library)
    }

    @Test(arguments: [
        OnboardingFixtures.Update.Situation.replaced, .needsApproval, .readOnly, .otherCopy,
    ])
    func thePendingViewFitsWhereTheUpdateEnds(_ situation: OnboardingFixtures.Update.Situation) async throws {
        let fixture = OnboardingFixtures.Update(situation)
        let model = fixture.model()
        await fixture.reach(model)
        try await Self.expectContained(fixture.pending(model), sizes: Self.library)
    }

    private static func expectContained(_ view: some View, sizes: [CGSize]) async throws {
        for size in sizes {
            try await expectContained(view, size: size)
        }
    }

    // A table that is wider than its view scrolls sideways and cuts its last column off at the edge.
    private static func expectContained(_ view: some View, size: CGSize) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!window.isVisible)
        let tables = Self.tables(in: host)
        try #require(!tables.isEmpty)
        for table in tables {
            let width = try #require(table.enclosingScrollView?.contentView.bounds.width)
            #expect(table.frame.width <= width + 0.5, "\(size): \(table.frame.width) points in \(width)")
            for row in 0..<table.numberOfRows {
                for column in 0..<table.numberOfColumns {
                    let content = table.view(atColumn: column, row: row, makeIfNecessary: false)?.subviews ?? []
                    for view in content {
                        #expect(
                            view.fittingSize.height <= view.frame.height + 0.5,
                            "\(size): row \(row) column \(column) needs \(view.fittingSize.height) of \(view.frame.height)"
                        )
                    }
                }
            }
        }
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
    }
}

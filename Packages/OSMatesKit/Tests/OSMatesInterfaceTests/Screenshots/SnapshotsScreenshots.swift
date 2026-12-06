import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The inspector state is new: it has no before image.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct SnapshotsScreenshots {
    let screenshots = Screenshots()
    // The library's detail at its default size, and at its narrowest beside the sidebar (ADR-0155 point 2).
    static let size = CGSize(width: 820, height: 640)
    static let narrow = CGSize(width: 460, height: 470)

    func expect(_ view: some View, _ surface: String, _ state: String, size: CGSize? = nil, small: CGSize? = nil)
        async throws
    {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        try await shots.expect(view, state, size: size ?? Self.size)
        try await shots.expect(view, state, small: true, size: small ?? Self.narrow)
    }

    // At its narrowest the table has the detail's width, which the inspector takes most of when it shows.
    func expect(_ model: SnapshotsModel, _ state: String, inspectorWhenNarrow: Bool = false) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "snapshots")
        try await shots.expect(snapshots(model, inspector: true), state, size: Self.size)
        try await shots.expect(snapshots(model, inspector: inspectorWhenNarrow), state, small: true, size: Self.narrow)
    }

    func snapshots(_ model: SnapshotsModel, inspector: Bool) -> some View {
        SnapshotsView(
            model: model, showsTakeSheet: .constant(false), isInspectorShown: .constant(inspector),
            host: SnapshotsHost())
    }

    @Test func snapshots() async throws {
        let fixture = try await SnapshotsFixture()
        let empty = try await fixture.model(of: fixture.empty)
        try await expect(empty, "empty")

        let model = try await fixture.model()
        try await expect(model, "list")

        let crash = try #require(model.snapshots.first { $0.record.isCrashConsistent })
        model.selection = crash.id
        try await expect(model, "crash-consistent", inspectorWhenNarrow: true)
        model.selection = model.snapshots.first?.id
        try await expect(model, "inspector", inspectorWhenNarrow: true)
        model.selection = nil

        let fresh = try #require(model.snapshots.last)
        try await expect(
            RenameSnapshotSheet(model: model, snapshot: fresh.record), "snapshots", "rename",
            size: CGSize(width: 440, height: 120), small: CGSize(width: 380, height: 120))

        try await fixture.pending(in: model) {
            try await expect(model, "pending")
        }
    }

    @Test func revertAlert() async throws {
        let fixture = try await SnapshotsFixture()
        let model = try await fixture.model()
        let target = try #require(model.snapshots.last?.record)
        let plan = try #require(model.revertPlan(for: target))
        try await shootAlert(SnapshotWords.revert(plan), isDefault: plan.revertIsDefault, state: "saved-first")
        try await fixture.turnOffSavingFirst()
        let unsaved = try #require(try await fixture.model().revertPlan(for: target))
        try await shootAlert(SnapshotWords.revert(unsaved), isDefault: unsaved.revertIsDefault, state: "nothing-saved")
    }

    @Test func takeSnapshot() async throws {
        let fixture = try await SnapshotsFixture()
        let stopped = try await fixture.model()
        let size = CGSize(width: 440, height: 220)
        let small = CGSize(width: 380, height: 240)
        try await expect(TakeSnapshotSheet(model: stopped), "take-snapshot", "stopped", size: size, small: small)
        try await fixture.run()
        let running = try await fixture.model()
        try await expect(TakeSnapshotSheet(model: running), "take-snapshot", "running", size: size, small: small)
    }

    // As the app's Confirmation builds it, drawn without its sheet.
    func shootAlert(_ words: ConfirmationWords, isDefault: Bool, state: String) async throws {
        for small in [false, true] {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = words.title
            alert.informativeText = words.message
            let action = alert.addButton(withTitle: words.action)
            if !isDefault {
                action.keyEquivalent = ""
            }
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.layout()
            let content = try #require(alert.window.contentView)
            let size = content.frame.size
            let shots = try await screenshots.shoot(
                { content }, surface: "revert-alert", state: state, size: size, small: small)
            for shot in shots {
                #expect(!shot.windowWasShown)
                #expect(shot.png.count > 1_000)
            }
        }
    }
}

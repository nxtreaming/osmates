import AppKit
import Foundation
import OSMatesInterface
import OSMatesPresentation
import OSMatesSBOM
import OSMatesTesting
import SwiftUI
import Testing

// Help > Acknowledgments over an SPDX document the test writes. The menu bar extra is an NSMenu, which draws only on
// screen, so its states need manual checks. The window's title bar and its search field do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MenuBarScreenshots {
    let screenshots = Screenshots()

    @Test func acknowledgments() async throws {
        let fixture = try AcknowledgmentsFixture()
        defer { fixture.remove() }
        let shots = LibraryShots(screenshots: screenshots, surface: "acknowledgments")

        let list = fixture.model()
        try await expect(list, "list", shots)

        let notice = fixture.model()
        notice.selection = AcknowledgmentsFixture.winFsp
        await notice.loadNotices()
        try #require(notice.selected?.name == "WinFsp")
        try await expect(notice, "notice", shots)

        let search = fixture.model()
        search.query = "no such component"
        try await expect(search, "no-results", shots)

        // A neutral path, which no Mac that draws this has.
        let missing = AcknowledgmentsModel(
            folder: URL(filePath: "/Users/alex/Applications/OSMates.app/Contents/Resources/Acknowledgments"))
        missing.load()
        try #require(missing.problem != nil)
        try await expect(missing, "unavailable", shots)
    }

    private func expect(_ model: AcknowledgmentsModel, _ state: String, _ shots: LibraryShots) async throws {
        let view = AcknowledgmentsView(model: model)
        try await shots.expect(view, state, size: AcknowledgmentsView.idealSize)
        try await shots.expect(view, state, small: true, size: AcknowledgmentsView.minimumSize)
    }
}

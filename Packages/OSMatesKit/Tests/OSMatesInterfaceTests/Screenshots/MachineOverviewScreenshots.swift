import AppKit
import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Overview, Info and creation details at the library's default and smallest sizes, in light and dark.
// The inspector draws separately because its split-view column and toolbar button need an interactive session.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineOverviewScreenshots {
    let screenshots = Screenshots()

    @Test func overview() async throws {
        for (state, facts) in OverviewFixtures.overviews() + OverviewFixtures.newOverviews() {
            let view = MachineOverview(facts)
            try expectDrawn(
                await screenshots.shoot(view, surface: "overview", state: state, size: OverviewFixtures.size))
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "overview", state: state, size: OverviewFixtures.smallest, small: true))
            try expectDrawn(
                await screenshots.shoot(view, surface: "overview", state: "\(state)-full", size: OverviewFixtures.full))
        }
    }

    @Test func infoInspector() async throws {
        for (state, facts) in OverviewFixtures.inspectors() {
            let view = MachineInfoInspector(facts)
            try expectDrawn(
                await screenshots.shoot(view, surface: "info-inspector", state: state, size: OverviewFixtures.inspector)
            )
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "info-inspector", state: state, size: OverviewFixtures.smallestInspector,
                    small: true))
        }
    }

    @Test func creation() async throws {
        for (state, creation) in OverviewFixtures.creations() {
            let view = CreationDetail(creation.entry, thumbnail: creation.thumbnail, refusal: creation.refusal)
            try expectDrawn(
                await screenshots.shoot(view, surface: "creation", state: state, size: OverviewFixtures.size))
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "creation", state: state, size: OverviewFixtures.smallest, small: true))
        }
    }
}

private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
    try #require(shots.count == Screenshots.Appearance.allCases.count)
    for shot in shots {
        #expect(!shot.windowWasShown, "\(shot.name)")
        #expect(shot.png.count > 1_000, "\(shot.name)")
    }
}

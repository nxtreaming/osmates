import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Move to…: a macOS machine with a drive that can leave the Mac, which says what iCloud does there, and an ExFAT stick
// no machine can go on (ADR-0159).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MoveMachineScreenshots {
    let screenshots = Screenshots()

    @Test func moveSheet() async throws {
        for (state, system) in [("macos-to-a-drive", GuestOperatingSystem.macOS), ("linux", .linux)] {
            let sheet = MoveMachineSheet(
                entry: LibraryFixtures.movable(system), volumes: LibraryFixtures.volumes, size: { 41 << 30 },
                move: { _ in })
            try expectDrawn(
                await screenshots.shoot(
                    sheet, surface: "move-machine", state: state, size: CGSize(width: 460, height: 360)))
        }
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}

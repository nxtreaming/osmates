import AppKit
import Foundation
import OSMatesTesting
import SwiftUI
import Testing

// The harness draws without a screen: no window it makes is ever shown, so it needs no Screen Recording permission and
// leaves the person's screen alone.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ScreenshotsTests {
    @Test func aSwiftUIViewDrawsAtTwiceItsPointsInAWindowNeverShown() async throws {
        let size = CGSize(width: 200, height: 60)
        for appearance in Screenshots.Appearance.allCases {
            let shot = try await Screenshots.render(
                Text(verbatim: "OSMates").padding(), size: size, appearance: appearance)
            #expect(!shot.windowWasShown)
            #expect(shot.pixelWidth == 400 && shot.pixelHeight == 120)
            #expect(NSBitmapImageRep(data: shot.png) != nil)
        }
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    @Test func anAppKitViewDrawsAlike() async throws {
        for appearance in Screenshots.Appearance.allCases {
            let shot = try await Screenshots.render(
                NSTextField(labelWithString: "OSMates"), size: CGSize(width: 160, height: 40), appearance: appearance)
            #expect(!shot.windowWasShown)
            #expect(shot.pixelWidth == 320 && shot.pixelHeight == 80)
            #expect(NSBitmapImageRep(data: shot.png) != nil)
        }
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    // Light and dark, in the names `make screenshots` lists, and only where OSMATES_SCREENSHOTS points.
    @Test func shotsAreWrittenOnlyToTheNamedFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "screenshots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let unset = Screenshots(environment: [:])
        #expect(unset.folder == nil)
        let none = try await unset.shoot(
            Text(verbatim: "a"), surface: "label", state: "plain", size: CGSize(width: 40, height: 20))
        #expect(none.allSatisfy { $0.file == nil })
        let set = Screenshots(environment: ["OSMATES_SCREENSHOTS": folder.path])
        try await set.shoot(Text(verbatim: "a"), surface: "label", state: "plain", size: CGSize(width: 40, height: 20))
        try await set.shoot(
            Text(verbatim: "a"), surface: "label", state: "plain", size: CGSize(width: 20, height: 20), small: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(
            names == [
                "label-plain-dark-small.png", "label-plain-dark.png", "label-plain-light-small.png",
                "label-plain-light.png",
            ])
    }
}

import AppKit
import Foundation
import OSMatesExpectations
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

    @Test func settlingWaitsForTheLastChangeAViewsTaskMakes() async throws {
        let seen = Seen()
        let host = NSHostingView(
            rootView: Counting().onPreferenceChange(CountKey.self) { count in
                MainActor.assumeIsolated { seen.count = count }
            })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 40), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        #expect(try await Screenshots.settle(host) { seen.count } == Counting.last)
        #expect(!window.isVisible)
    }

    @Test func aViewThatKeepsChangingFailsAtTheLimit() async throws {
        let seen = Seen()
        await #expect(throws: Screenshots.Unsettled.self) {
            try await Screenshots.settle(NSView(), within: .milliseconds(100)) {
                seen.count += 1
                return seen.count
            }
        }
    }

    @Test func aCancelEndsTheWait() async throws {
        let seen = Seen()
        let settling = Task {
            try await Screenshots.settle(NSView()) {
                seen.count += 1
                return seen.count
            }
        }
        try await eventually { seen.count > 3 }
        settling.cancel()
        await #expect(throws: CancellationError.self) { try await settling.value }
    }
}

@MainActor
private final class Seen {
    var count = 0
}

private struct Counting: View {
    static let last = 3
    @State private var count = 0

    var body: some View {
        Text(verbatim: "\(count)")
            .preference(key: CountKey.self, value: count)
            .task {
                while count < Self.last {
                    await Task.yield()
                    count += 1
                }
            }
    }
}

private struct CountKey: PreferenceKey {
    static var defaultValue: Int { 0 }

    static func reduce(value: inout Int, nextValue: () -> Int) {
        value = nextValue()
    }
}

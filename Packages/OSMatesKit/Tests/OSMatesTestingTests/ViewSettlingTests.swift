import AppKit
import Foundation
import OSMatesExpectations
import OSMatesTesting
import SwiftUI
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ViewSettlingTests {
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
        #expect(try await ViewSettling.settle(host) { seen.count } == Counting.last)
        #expect(!window.isVisible)
    }

    @Test func aViewThatKeepsChangingFailsAtTheLimit() async throws {
        let seen = Seen()
        await #expect(throws: ViewSettling.Unsettled.self) {
            try await ViewSettling.settle(NSView(), within: .milliseconds(100)) {
                seen.count += 1
                return seen.count
            }
        }
    }

    @Test func aCancelEndsTheWait() async throws {
        let seen = Seen()
        let settling = Task {
            try await ViewSettling.settle(NSView()) {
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

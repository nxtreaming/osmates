import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Activity and Recordings as the library's detail shows them, at its default and smallest widths. The window's
// toolbar, menus and a selected row's emphasis do not draw here: Activity's toolbar controls draw in a row of their
// own.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct ActivityRecordingsScreenshots {
    static let size = CGSize(width: 820, height: 640)
    static let smallest = CGSize(width: 460, height: 480)
    static let inspector = CGSize(width: 320, height: 640)

    let screenshots = Screenshots()

    @Test func activity() async throws {
        let fixtures = try await AgentsFixtures.activity()
        let model: ActivityModel = fixtures.model
        try await shoot(fixtures, "default")
        let row = try #require(model.rows.first { $0.tool?.name == "vm_exec" && $0.outcome == .failed })
        let inspector = RecordInspector(row: row)
            .environment(model)
            .environment(\.agentsHandlers, AgentsHandlers())
        try await expect(
            inspector, surface: "activity-inspector", state: "default", sizes: [(Self.inspector, false)])
        try await toolbar(fixtures, "default")
        model.filter.search = "zzz"
        try await shoot(fixtures, "filtered-empty")
        model.filter.search = ""
        model.filter.session = AgentsFixtures.claude.session
        try await shoot(fixtures, "session")
        try await toolbar(fixtures, "session")
        model.filter.session = nil
        try await otherMachine(fixtures, "default")
        // The sheet's closing forgets what it read.
        await model.readOtherMachines()
        guard case .read(let machines)? = model.otherMachines else {
            Issue.record("Other Machine… read nothing")
            return
        }
        let deleted = try #require(machines.first { $0.deleted != nil })
        model.show(machine: deleted.id, names: Set(deleted.names))
        model.endOtherMachines()
        try await toolbar(fixtures, "deleted-machine")
        model.machineChoice = .all

        let empty = try await AgentsFixtures.activity(written: false)
        try await shoot(empty, "empty")

        let unlisted = try await AgentsFixtures.activity(listsMachines: false)
        try await otherMachine(unlisted, "problem")
    }

    // The sheet once it read the trail's machines, or failed to.
    private func otherMachine(_ fixtures: AgentsFixtures, _ state: String) async throws {
        await fixtures.model.readOtherMachines()
        let view = OtherMachineView(model: fixtures.model) {}
            .environment(fixtures.model)
        try await expect(
            view, surface: "activity-other-machine", state: state,
            sizes: [(OtherMachineView.idealSize, false), (OtherMachineView.minimumSize, true)])
    }

    @Test func recordings() async throws {
        let fixtures = try await AgentsFixtures.recordings()
        try await shootRecordings(fixtures, "list") { RecordingsView() }
        try await shootRecordings(fixtures, "default", surface: "recording") {
            RecordingView(opened: RecordingsModel.Opened(id: fixtures.recorded))
        }
        let windows = try await AgentsFixtures.recordings(name: "windows", system: .windows, engine: .hypervisor)
        try await shootRecordings(windows, "own-engine", surface: "recording") {
            RecordingView(opened: RecordingsModel.Opened(id: windows.recorded))
        }
        let empty = try await AgentsFixtures.recordings(seeded: false)
        try await shootRecordings(empty, "empty") { RecordingsView() }
    }

    // The toolbar's controls in a row, as the window's toolbar holds them.
    private func toolbar(_ fixtures: AgentsFixtures, _ state: String) async throws {
        // A toolbar hides a picker's label and shows a toggle as a button.
        let view = HStack {
            ActivityRangePicker()
            ActivityMachinePicker(isChoosingOther: .constant(false))
            ActivityFromPicker()
            ActivityProblemsToggle()
                .toggleStyle(.button)
            if fixtures.model.filter.session != nil {
                ActivityAllSessionsButton()
            }
        }
        .labelsHidden()
        .fixedSize()
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .environment(fixtures.model)
        try await expect(
            view, surface: "activity-toolbar", state: state, sizes: [(CGSize(width: 1000, height: 56), false)])
    }

    private func shoot(_ fixtures: AgentsFixtures, _ state: String) async throws {
        await fixtures.model.waitForRows()
        let view = ActivityView(isInspectorShown: .constant(false))
            .environment(fixtures.model)
            .environment(\.agentsHandlers, AgentsHandlers())
        try await expect(view, surface: "activity", state: state)
    }

    private func shootRecordings(
        _ fixtures: AgentsFixtures.Recordings, _ state: String, surface: String = "recordings",
        _ view: () -> some View
    ) async throws {
        let shown = view()
            .environment(fixtures.model)
            .environment(
                \.agentsHandlers,
                AgentsHandlers(
                    recording: { _ in fixtures.recording() }, screenImage: AgentsFixtures.image,
                    machines: [(id: VirtualMachineID(), name: "ubuntu")]))
        try await expect(shown, surface: surface, state: state)
    }

    private func expect(
        _ view: some View, surface: String, state: String,
        sizes: [(CGSize, Bool)] = [(Self.size, false), (Self.smallest, true)]
    ) async throws {
        for (size, small) in sizes {
            var drawn: [NSView] = []
            for appearance in Screenshots.Appearance.allCases {
                drawn.append(try await Self.settled(view, size: size, appearance: appearance))
            }
            let shots = try await screenshots.shoot(
                { drawn.isEmpty ? NSView() : drawn.removeFirst() }, surface: surface, state: state, size: size,
                small: small)
            try #require(shots.count == Screenshots.Appearance.allCases.count)
            for shot in shots {
                #expect(!shot.windowWasShown, "\(shot.name)")
                #expect(shot.png.count > 1_000, "\(shot.name)")
            }
        }
    }

    // SwiftUI fills tables and runs a view's tasks, the loads among them, on later turns of the main queue, which the
    // harness's own turns do not reach; moved into the harness's window, the view would load again. It is drawn here
    // once settled at `size`, the harness's 2x, and the harness shoots that image as it is. The hosting view takes the
    // size it is given, as the harness's own does, not one its content asks for.
    private static func settled(
        _ view: some View, size: CGSize, appearance: Screenshots.Appearance
    ) async throws -> NSView {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance.name)
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)
        window.contentView = content
        defer { window.close() }
        for _ in 0..<20 {
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        window.displayIfNeeded()
        #expect(!window.isVisible)
        let bounds = host.bounds
        try #require(bounds.size == size, "drawn at \(bounds.size), not \(size)")
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = bounds.size
        host.effectiveAppearance.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: bounds, to: rep)
        }
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let drawn = NSImageView(image: image)
        drawn.imageScaling = .scaleNone
        return drawn
    }
}

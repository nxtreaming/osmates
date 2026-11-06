import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import OSMatesInterface

// Part 14's machine window in light and dark, which `make screenshots` writes for the pull request: its content (the
// display, the agent's pointer or the state page) and the agent's accessory, each drawn as a window's content, at a
// default size and at the smallest content size the window's sizing rules allow the machine. The title bar with its
// subtitle, the toolbar, full screen, the Dock itself and VoiceOver's announcements do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MachineWindowScreenshots {
    let screenshots = Screenshots()

    // A machine as the window sizes it on a Retina screen.
    struct Fixture {
        var machine: String
        var traits: MachineTraits
        var display: DisplaySpec
        // Prefixes the state's name for a fixture other than the Linux machine.
        var prefix: String?

        // As MachineWindowController sets the window's contentMinSize.
        var smallest: CGSize {
            let minimum = DisplayWindowSizing(
                display: display, engine: traits.engine, system: traits.system, screenScale: 2
            ).minimumContentSize
            return CGSize(width: minimum.width, height: minimum.height)
        }

        static let defaultSize = CGSize(width: 800, height: 560)

        var sizes: [(CGSize, Bool)] {
            [(Self.defaultSize, false), (smallest, true)]
        }

        func name(_ state: State) -> String {
            [prefix, state.name].compactMap(\.self).joined(separator: "-")
        }
    }

    // 320 x 320 points.
    static let linux = Fixture(
        machine: "ubuntu",
        traits: MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false)),
        display: DisplaySpec(width: 1024, height: 768))
    // 160 x 160 points, the smallest window of any machine.
    static let macOS = Fixture(
        machine: "macos-26",
        traits: MachineTraits(engine: .virtualization, system: .macOS, origin: .library(isEphemeral: false)),
        display: DisplaySpec(width: 1920, height: 1200, scale: 2), prefix: "macos")
    static let lease = MachineLease(
        machine: VirtualMachineID(UUID(uuidString: "6F1C2B0E-3D4A-4E59-9A7B-0C1D2E3F4A5B")!),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))
    static var pausedLease: MachineLease {
        var lease = lease
        lease.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        return lease
    }

    struct State {
        var name: String
        var report: MachineReport
        var capture: CaptureState.Cue?
        var pointer = false
        // A macOS machine's start in line (ADR-0104).
        var wait: MacOSWait?
    }

    static let states: [State] = [
        State(name: "running", report: MachineReport(state: .running)),
        State(name: "captured", report: MachineReport(state: .running), capture: .keyboard),
        State(
            name: "agent-driving", report: MachineReport(state: .running, control: ControlState(lease, recorded: true)),
            pointer: true),
        State(
            name: "agent-paused",
            report: MachineReport(state: .running, control: ControlState(pausedLease, canUndo: true))),
        State(name: "paused-person", report: MachineReport(state: .paused, pauseReason: .person)),
        State(
            name: "paused-disk-full",
            report: MachineReport(state: .paused, pauseReason: .volumeFull(path: "/Users/you/OSMates"))),
        State(name: "stopped", report: MachineReport(state: .stopped)),
        State(
            name: "failed",
            report: MachineReport(state: .failed, detail: "The guest stopped with an error: its kernel panicked.")),
        State(name: "suspended", report: MachineReport(state: .suspended, detail: "Its memory is saved on this Mac.")),
    ]

    // The macOS machine's window shows only the page here: its display is any guest's.
    static var macOSPages: [State] {
        states.filter { MachineStatePage.Content($0.report, traits: macOS.traits, machine: macOS.machine) != nil } + [
            State(
                name: "waiting-to-start", report: MachineReport(state: .stopped),
                wait: MacOSWait(running: ["sequoia", "tahoe"], place: 1))
        ]
    }

    @Test func machineWindowInEveryState() async throws {
        for (fixture, states) in [(Self.linux, Self.states), (Self.macOS, Self.macOSPages)] {
            for state in states {
                for (size, small) in fixture.sizes {
                    try expectDrawn(
                        await screenshots.shoot(
                            { Self.content(state, fixture: fixture, size: size) }, surface: "machine-window",
                            state: fixture.name(state), size: size, small: small))
                }
            }
        }
    }

    @Test func controlAccessoryWhileAnAgentHasTheLease() async throws {
        for fixture in [Self.linux, Self.macOS] {
            for state in Self.states {
                guard let control = state.report.control else { continue }
                for (size, small) in fixture.sizes {
                    let height = AccessoryHost.height(control, width: size.width)
                    try expectDrawn(
                        await screenshots.shoot(
                            { AccessoryHost(control, width: size.width) }, surface: "control-accessory",
                            state: fixture.name(state), size: CGSize(width: size.width, height: height),
                            small: small))
                }
            }
        }
    }

    static let machines: [(String, String)] = [
        ("ubuntu", "0B6E2D7A-1F3C-4A5B-8C9D-0E1F2A3B4C5D"), ("win11", "9A8B7C6D-5E4F-4031-8213-A4B5C6D7E8F9"),
        ("macos-26", "3C2B1A09-8F7E-4D6C-9B5A-4E3F2D1C0B9A"),
    ]

    @Test func dockTilesOfThreeMachines() async throws {
        try expectDrawn(
            await screenshots.shoot(
                { Self.dockTiles() }, surface: "dock-tile", state: "three-machines",
                size: CGSize(width: 464, height: 160)))
    }

    // The generic app icon stands in for OSMates', which a package test has no bundle for.
    static func dockTiles() -> NSView {
        let appIcon = NSWorkspace.shared.icon(for: .applicationBundle)
        let tiles = machines.map { name, id in
            let view = NSImageView(image: DockTile.image(appIcon: appIcon, name: name, id: UUID(uuidString: id)!))
            view.imageScaling = .scaleProportionallyUpOrDown
            view.widthAnchor.constraint(equalToConstant: 128).isActive = true
            view.heightAnchor.constraint(equalToConstant: 128).isActive = true
            return view
        }
        let stack = NSStackView(views: tiles)
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        return stack
    }

    // MARK: - The window's content

    // As MachineWindowController fills it, over fixtures: the state page, or the display with the agent's pointer.
    static func content(_ state: State, fixture: Fixture, size: CGSize) -> NSView {
        if let content = MachineStatePage.Content(
            state.report, traits: fixture.traits, machine: fixture.machine, isStarting: state.wait != nil,
            wait: state.wait)
        {
            return MachineStatePage.hostingView(MachineStatePage(content) { _ in })
        }
        let display = fixture.display
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        let screen = DisplayLayout.frame(
            width: display.width, height: display.height, in: content.bounds, backingScale: 2)
        content.addSubview(Console(frame: screen))
        if state.pointer {
            let pointer = AgentPointerView(frame: content.bounds)
            pointer.holder = lease.holder.name
            let tip = DisplayLayout.point(
                ofPixel: DisplayPoint(x: 412, y: 300), width: display.width, height: display.height, in: content.bounds,
                backingScale: 2)
            AgentPointerView.withoutAnimation {
                pointer.pointerPosition = tip
                pointer.pointerOpacity = 1
                pointer.showTarget(at: tip)
            }
            content.addSubview(pointer)
        }
        return content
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

// The accessory's view with its controller, at the height a window's title bar gives it.
private final class AccessoryHost: NSView {
    private let accessory: ControlAccessory

    init(_ control: ControlState, width: CGFloat) {
        accessory = ControlAccessory(target: NSObject())
        accessory.show(control)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height(control, width: width)))
        accessory.view.frame = bounds
        accessory.view.autoresizingMask = [.width, .height]
        addSubview(accessory.view)
        for _ in 0..<4 {
            layoutSubtreeIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // In a window that is never ordered on screen.
    static func height(_ control: ControlState, width: CGFloat) -> CGFloat {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let accessory = ControlAccessory(target: NSObject())
        accessory.show(control)
        window.addTitlebarAccessoryViewController(accessory)
        for _ in 0..<4 {
            window.layoutIfNeeded()
            accessory.view.layoutSubtreeIfNeeded()
        }
        return accessory.view.frame.height.rounded(.up)
    }
}

// A guest's text console, drawn for the fixture: no image of a real machine.
private final class Console: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.08, alpha: 1).setFill()
        bounds.fill()
        let lines = [
            "Debian GNU/Linux 13 ubuntu hvc0", "", "ubuntu login: you", "Password:",
            "Last login: Fri Nov  6 14:02:11 on hvc0", "you@ubuntu:~$ uname -m", "aarch64", "you@ubuntu:~$ _",
        ]
        let font = NSFont.monospacedSystemFont(ofSize: max(8, bounds.width / 64), weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.85, alpha: 1)]
        for (index, line) in lines.enumerated() {
            (line as NSString).draw(
                at: NSPoint(x: 12, y: 12 + CGFloat(index) * font.pointSize * 1.5), withAttributes: attributes)
        }
    }
}

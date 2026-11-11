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

// Machine window content in light and dark: the display, the agent's pointer or the state page, and the agent's
// accessory, each drawn at the default and smallest content sizes the window's sizing rules allow. The title bar with its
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
        var wait: StartWait?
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
                wait: StartWait(running: ["sequoia", "tahoe"], place: 1))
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

    // ADR-0177: a macOS guest that an update left 1.75 GB of the machine's 8 GiB.
    @Test func memoryAccessoryWhileTheGuestIsShortOfMemory() async throws {
        let shortfall = try #require(MacOSMemoryShortfall(usable: 1_879_048_192, configured: 8 << 30))
        for (size, small) in Self.macOS.sizes {
            let height = MemoryAccessoryHost.height(shortfall, width: size.width)
            try expectDrawn(
                await screenshots.shoot(
                    { MemoryAccessoryHost(shortfall, width: size.width) }, surface: "memory-accessory",
                    state: "macos-short", size: CGSize(width: size.width, height: height), small: small))
        }
    }

    // At the Dock's largest size, 128 points; the third machine has no frame yet.
    @Test func dockTilesOfThreeMachines() async throws {
        let desktops = try DesktopFixture.desktops()
        let appIcon = screenshots.appIcon
        try expectDrawn(
            await screenshots.shoot(
                { Self.dockTiles(desktops, appIcon: appIcon) }, surface: "dock-tile", state: "three-machines",
                size: CGSize(width: 464, height: 160)))
    }

    // Without a content view the Dock draws the app's icon itself.
    static func dockTiles(_ desktops: [Screenshot], appIcon: NSImage) -> NSView {
        let side = NSRect(x: 0, y: 0, width: 128, height: 128)
        var tiles: [NSView] = desktops.map { screen in
            let tile = DockTileView(frame: side, appIcon: appIcon)
            tile.screen = screen
            return tile
        }
        let plain = NSImageView(image: appIcon)
        plain.imageScaling = .scaleProportionallyUpOrDown
        tiles.append(plain)
        for tile in tiles {
            tile.widthAnchor.constraint(equalToConstant: side.width).isActive = true
            tile.heightAnchor.constraint(equalToConstant: side.height).isActive = true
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

// The memory accessory's view with its controller, at the height a window's title bar gives it.
private final class MemoryAccessoryHost: NSView {
    private let accessory: MemoryAccessory

    init(_ shortfall: MacOSMemoryShortfall, width: CGFloat) {
        accessory = MemoryAccessory(target: NSObject())
        accessory.show(shortfall)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height(shortfall, width: width)))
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
    static func height(_ shortfall: MacOSMemoryShortfall, width: CGFloat) -> CGFloat {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let accessory = MemoryAccessory(target: NSObject())
        accessory.show(shortfall)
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

// A Linux and a Windows desktop: real ones from SCREENSHOT_FRAMES, which no repository file holds, else drawn ones.
private enum DesktopFixture {
    static func desktops(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> [Screenshot] {
        guard let folder = environment["OSMATES_SCREENSHOT_FRAMES"], !folder.isEmpty else { return [topBar, taskbar] }
        return try ["top-bar", "taskbar"].map { name in
            let png = try Data(contentsOf: URL(filePath: folder).appending(path: "\(name).png"))
            let pixels = try #require(NSBitmapImageRep(data: png))
            return Screenshot(png: png, width: pixels.pixelsWide, height: pixels.pixelsHigh)
        }
    }

    static let topBar = screen { bounds in
        fill(bounds, NSColor(srgbRed: 0.29, green: 0.25, blue: 0.45, alpha: 1))
        fill(CGRect(x: 0, y: bounds.maxY - 28, width: bounds.width, height: 28), NSColor(white: 0.1, alpha: 1))
        window(CGRect(x: 700, y: 240, width: 440, height: 360), content: NSColor(white: 0.98, alpha: 1))
        window(CGRect(x: 160, y: 140, width: 720, height: 480), content: NSColor(white: 0.14, alpha: 1))
        for line in 0..<9 {
            fill(
                CGRect(x: 184, y: 560 - CGFloat(line) * 40, width: CGFloat(200 + (line * 97) % 400), height: 14),
                NSColor(white: 0.8, alpha: 1))
        }
    }

    static let taskbar = screen { bounds in
        fill(bounds, NSColor(srgbRed: 0.12, green: 0.38, blue: 0.68, alpha: 1))
        window(CGRect(x: 240, y: 170, width: 800, height: 520), content: NSColor(white: 0.98, alpha: 1))
        for line in 0..<7 {
            fill(
                CGRect(x: 272, y: 600 - CGFloat(line) * 56, width: CGFloat(300 + (line * 131) % 400), height: 18),
                NSColor(white: 0.75, alpha: 1))
        }
        fill(CGRect(x: 0, y: 0, width: bounds.width, height: 48), NSColor(white: 0.94, alpha: 1))
        let colors: [NSColor] = [.systemBlue, .systemYellow, .systemGreen, .systemOrange, .systemTeal]
        for (index, color) in colors.enumerated() {
            fill(CGRect(x: 540 + CGFloat(index) * 44, y: 10, width: 28, height: 28), color)
        }
    }

    // Drawn at 1280 by 800 points into 256 by 160 pixels, and kept as the PNG a thumbnail is.
    static func screen(_ draw: (CGRect) -> Void) -> Screenshot {
        let (width, height) = (256, 160)
        guard
            let pixels = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return Screenshot(png: Data(), width: width, height: height) }
        pixels.size = NSSize(width: 1280, height: 800)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: pixels)
        draw(CGRect(x: 0, y: 0, width: 1280, height: 800))
        NSGraphicsContext.restoreGraphicsState()
        return Screenshot(
            png: pixels.representation(using: .png, properties: [:]) ?? Data(), width: width, height: height)
    }

    static func fill(_ rect: CGRect, _ color: NSColor) {
        color.setFill()
        rect.fill()
    }

    static func window(_ frame: CGRect, content: NSColor) {
        fill(frame, content)
        fill(CGRect(x: frame.minX, y: frame.maxY - 32, width: frame.width, height: 32), NSColor(white: 0.88, alpha: 1))
    }
}

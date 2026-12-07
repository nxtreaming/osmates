import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
import Synchronization
import Testing
import Virtualization

@testable import OSMatesVirtualization

// An accelerated run's later displays on Apple Virtualization: each port's window, its reads at the size the guest set
// it up at, its connection and the layout its pointer maps by (ADR-0226).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScanoutPortsTests {
    typealias A = AcceleratedGPUTests

    // The GPU a run holds, with the connections it was asked for.
    final class Ports: AcceleratedDisplay, @unchecked Sendable {
        let gpu: VirglGPU
        let connections = Mutex<[Set<Int>]>([])

        init(_ gpu: VirglGPU) {
            self.gpu = gpu
        }

        func stop() {
            gpu.stop()
        }

        func resize(display index: Int, to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool {
            read()
            return true
        }

        func setConnections(_ connected: Set<Int>, read: @escaping @Sendable () -> Void) {
            connections.withLock { $0.append(connected) }
            read()
        }

        func replaceDisplay(of configuration: VZVirtualMachineConfiguration) {}
    }

    static let display = DisplaySpec(width: 1280, height: 800)
    static let timing = DisplayStream.Timing(
        startDeadline: .seconds(10), captureDeadline: .seconds(10), captureInterval: .milliseconds(20),
        screenshotWait: .seconds(10), drawnWithin: .seconds(10), retryEvery: .milliseconds(400),
        idleTimeout: .seconds(1), idleCheck: .milliseconds(50))

    let renderer = FakeGPURenderer()
    let device: Ports
    let ports: ScanoutPorts

    init() throws {
        let gpu = VirglGPU(
            displays: (0..<4).map { GPUDisplay(width: 1280, height: 800, edid: nil, isConnected: $0 < 2) })
        let renderer = renderer
        try gpu.start { renderer }
        device = Ports(gpu)
        ports = ScanoutPorts(
            gpu: device, count: 4, connected: 2, display: Self.display, machine: "v1",
            cursorShapes: GuestCursorShapes(), timing: Self.timing
        ) { _ in }
    }

    func send(_ bytes: [UInt8]) async throws {
        let request = try GPURequest(Data(bytes))
        await withCheckedContinuation { continuation in
            device.gpu.execute(request, on: .control) { _ in continuation.resume() }
        }
    }

    // A 64 by 48 resource on scanout 0 and another of 96 by 60 on scanout 1, as a desktop of two outputs sets them up.
    func setUp() async throws {
        try await send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 64, 48))
        try await send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 64, 48, 0, 1))
        try await send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 2, 96, 60))
        try await send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 96, 60, 1, 2))
    }

    func window(for port: ScanoutPorts.Port) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 96, height: 60), styleMask: [.titled], backing: .buffered,
            defer: false)
        port.view.frame = NSRect(x: 0, y: 0, width: 96, height: 60)
        window.contentView?.addSubview(port.view)
        return window
    }

    // A window for each display after the first, which opens once the guest sets it up while its port is connected;
    // its screenshots are of its own scanout, at the size the guest set it up at.
    @Test func aLaterDisplayReadsItsOwnScanout() async throws {
        defer { device.stop() }
        #expect(ports.windowSources.map(\.index) == [1, 2, 3])
        let source = try #require(ports.windowSources.first)
        #expect(source.focusView === ports.port(1)?.view.input, "the view under the scanout takes the focus")
        var sizes: [DisplaySpec] = []
        var connections: [Bool] = []
        source.follow { sizes.append($0) }
        source.followConnection { connections.append($0) }
        #expect(sizes.isEmpty && connections == [true], "connected, and not set up yet")

        try await setUp()
        ports.scanoutChanged(1, to: device.gpu.shown(onScanout: 1))
        #expect(sizes == [DisplaySpec(width: 96, height: 60)])
        let port = try #require(ports.port(1))
        let window = window(for: port)
        defer { withExtendedLifetime(window) {} }
        let (image, frame) = try await port.stream.latest()
        #expect(image.width == 96 && image.height == 60 && frame.number >= 1)
        let read = try #require(renderer.current.reads.last)
        #expect(read.frame.scanout?.resource == 2 && read.width == 96 && read.height == 60)
        #expect(port.view.input.shown == DisplaySpec(width: 96, height: 60))
    }

    // Connections apply to the views first, then to the GPU, port 0 always; displays list each port.
    @Test func connectionsReachTheWindowsAndTheGPU() async throws {
        defer { device.stop() }
        var connections: [Bool] = []
        ports.windowSources[1].followConnection { connections.append($0) }
        ports.connect([2])
        #expect(ports.connected == [0, 2] && connections == [false, true])
        #expect(device.connections.withLock { $0 } == [[0, 2]])
        try await setUp()
        ports.scanoutChanged(1, to: device.gpu.shown(onScanout: 1))
        let displays = ports.machineDisplays(first: Self.display, tabletOpen: true)
        #expect(displays.connected == [0, 2])
        #expect(displays.displays[1].width == 96 && !displays.displays[1].connected)

        var sizes: [DisplaySpec] = []
        ports.windowSources[0].follow { sizes.append($0) }
        ports.connect([1])
        #expect(ports.port(1)?.shown == nil && sizes.count == 1, "the guest sets it up again")
        ports.scanoutChanged(1, to: device.gpu.shown(onScanout: 1))
        #expect(sizes == [DisplaySpec(width: 96, height: 60), DisplaySpec(width: 96, height: 60)], "its window opens")
        #expect(displays.source == .device && displays.displays[0].takesPointer && !displays.displays[2].takesPointer)
    }

    // No display takes the pointer before the agent opened its tablet; a later one also waits for the layout, which
    // its pointer then maps by, on a desktop the agent reads.
    @Test func aLaterDisplayTakesThePointerThroughTheAgentsLayout() async throws {
        defer { device.stop() }
        try await setUp()
        ports.scanoutChanged(1, to: device.gpu.shown(onScanout: 1))
        let display0 = AcceleratedInputView(shown: Self.display) { _ in }
        let later = try #require(ports.port(1)?.view.input)
        ports.followPointerAccess(display0: display0, tabletOpen: false)
        #expect(display0.access == .everyDisplayWaitsForAgent && later.access == .everyDisplayWaitsForAgent)
        ports.followPointerAccess(display0: display0, tabletOpen: true)
        #expect(display0.access == .takes && later.access == .waitsForAgent)

        let guessed = ports.tabletMap(first: (1280, 800))
        #expect(!guessed.takesEveryDisplay && guessed.layout?.displays.map(\.x) == [0, 64], "side by side")
        #expect(throws: InputError.displayLayoutUnknown(1)) { try guessed.check(DisplayPoint(x: 0, y: 0, display: 1)) }

        let layout = DesktopLayout(
            desktop: "x11", units: .pixels,
            displays: [
                DesktopLayout.Display(display: 0, connector: "Virtual-1", x: 0, y: 0, width: 1280, height: 800),
                DesktopLayout.Display(display: 1, connector: "Virtual-2", x: 1280, y: 0, width: 96, height: 60),
            ])
        ports.setDesktopLayout(layout, source: .agent)
        ports.followPointerAccess(display0: display0, tabletOpen: true)
        #expect(later.access == .takes)
        let map = ports.tabletMap(first: (1280, 800))
        try map.check(DisplayPoint(x: 95, y: 59, display: 1))
        #expect(map.takesEveryDisplay && Int(map.tablet(DisplayPoint(x: 0, y: 0, display: 1)).x) > 32767 * 1280 / 1376)
        let displays = ports.machineDisplays(first: Self.display, tabletOpen: true)
        #expect(displays.source == .agent && displays.displays[1].place?.x == 1280 && displays.displays[1].takesPointer)

        ports.setDesktopLayout(nil, source: .unreadable("another desktop"))
        ports.followPointerAccess(display0: display0, tabletOpen: true)
        #expect(later.access == .desktopUnreadable && display0.access == .takes)
        ports.followPointerAccess(display0: display0, tabletOpen: false)
        #expect(
            later.access == .everyDisplayWaitsForAgent && display0.access == .everyDisplayWaitsForAgent,
            "a tablet that closed takes no pointer on any display")
    }
}

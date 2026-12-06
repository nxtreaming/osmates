import AppKit
import Foundation
import Metal
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesTesting
import QuartzCore
import SwiftUI
import Testing

@testable import OSMatesPresentation

// The toolbar, the menus, a selected row's emphasis and the Agents destinations' views, which the app keeps, do not
// draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct LibraryScreenshots {
    let screenshots = Screenshots()

    @Test func library() async throws {
        let items = LibraryFixtures.items()
        let library = items.filter { $0.isInLibrary && !$0.isTemporary }
        let macs = LibraryFixtures.macs()
        let renamed = try #require(library.first { $0.name == "Ubuntu" }?.id)
        let states: [(String, AnyView)] = [
            ("machines", shell(library, detail: .noSelection)),
            // Rename… selects the row and puts a field in place of its name, the text selected (ADR-0235).
            ("renaming", shell(library, detail: .noSelection, selection: .machine(renamed), renaming: renamed)),
            ("temporary-and-not-in-library", shell(items, detail: .noSelection)),
            ("empty", shell([], detail: .noMachines)),
            ("loading", shell(items, detail: .loading)),
            ("no-results", shell([], detail: .noResults, search: "zzz")),
            ("remote-mac", shell(items, detail: .remoteMac(macs[0]), macs: macs, selection: .remoteMac(macs[0].id))),
            (
                "remote-mac-unreachable",
                shell(items, detail: .remoteMac(macs[1]), macs: macs, selection: .remoteMac(macs[1].id))
            ),
        ]
        let shots = LibraryShots(screenshots: screenshots)
        for (state, view) in states {
            try await shots.expect(view, state)
            try await shots.expect(view, state, small: true)
        }
    }

    // ADR-0232: each problem with its own title, words and next step.
    @Test func backgroundService() async throws {
        let items = LibraryFixtures.items().filter { $0.isInLibrary && !$0.isTemporary }
        let notResponding = Explanation(
            problem: "The connection to osmatesd was interrupted.", suggestion: "Try again, or restart this Mac.")
        let states: [(String, BackgroundServiceState, String?)] = [
            ("service-off", .off, nil),
            ("service-approval", .waitingForApproval, nil),
            ("service-did-not-start", .didNotStart(.failed("The operation couldn’t be completed.")), nil),
            ("service-missing", .missingFromApp, nil),
            ("service-not-responding", .notResponding(notResponding), nil),
            ("service-off-file-waiting", .off, "debian-13.iso"),
        ]
        let shots = LibraryShots(screenshots: screenshots)
        for (state, service, file) in states {
            let view = shell(items, detail: .unavailable, unavailable: LibraryUnavailable(service, waitingFile: file))
            try await shots.expect(view, state)
            try await shots.expect(view, state, small: true)
        }
    }

    @Test func machineFilterPicker() async throws {
        let library = LibraryFixtures.items().filter(\.isInLibrary).map { ($0.id, $0.name) }
        let filter = MachineFilter(library: library, audited: [])
        let picker = Form {
            MachineFilterPicker(filter, selection: .constant(filter.choices[1]))
            MachineFilterPicker(filter, selection: .constant(.all))
        }
        .formStyle(.grouped)
        let shots = LibraryShots(screenshots: screenshots, surface: "machine-filter-picker")
        try await shots.expect(picker, "chosen", size: CGSize(width: 420, height: 140))
    }

    private func shell(
        _ entries: [LibraryEntry], detail: LibraryDetail, search: String = "", macs: [RemoteMacsModel.Mac] = [],
        selection: SidebarItem? = nil, unavailable: LibraryUnavailable = LibraryUnavailable(.off),
        renaming: VirtualMachineID? = nil
    ) -> AnyView {
        AnyView(
            LibraryShell(
                selection: .constant(selection), machineView: .constant(.overview),
                sections: LibrarySections(entries: entries, remoteMacs: macs),
                detail: detail, search: .constant(search), unavailable: unavailable,
                destination: { _ in EmptyView() }, updatePending: { EmptyView() }
            )
            .environment(\.libraryHandlers, LibraryHandlers(renaming: renaming.map { LibraryRenaming(machine: $0) })))
    }
}

// SwiftUI fills a List's rows on later turns of the main queue, which the harness's own turns do not reach. A
// sidebar's text is vibrant: Core Animation's filters blend it with the glass behind, and the harness's bitmap of the
// view draws it without them, nearly black in dark. A CARenderer draws the settled layers with their filters, over the
// window's background, and the harness shoots that image.
@MainActor
struct LibraryShots {
    static let size = CGSize(width: 1040, height: 700)
    static let narrow = CGSize(width: 640, height: 520)

    let screenshots: Screenshots
    var surface = "library"

    func expect(_ view: some View, _ state: String, small: Bool = false, size: CGSize? = nil) async throws {
        let size = size ?? (small ? Self.narrow : Self.size)
        let hosts = HostQueue()
        for appearance in Screenshots.Appearance.allCases {
            hosts.views.append(try await Self.settled(view, size: size, appearance: appearance))
        }
        let shots = try await screenshots.shoot(
            { hosts.next() }, surface: surface, state: state, size: size, small: small)
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }

    private static func settled(
        _ view: some View, size: CGSize, appearance: Screenshots.Appearance
    ) async throws -> NSView {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance.name)
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        window.displayIfNeeded()
        #expect(!window.isVisible)
        // Without Metal the harness draws the view itself.
        guard let image = rendered(host, size: size, appearance: window.appearance) else {
            window.contentView = nil
            return host
        }
        let shown = NSImageView(image: NSImage(cgImage: image, size: size))
        shown.imageScaling = .scaleAxesIndependently
        return shown
    }

    // At the harness's 2x. The layers leave the window, which is closed after.
    private static func rendered(_ host: NSView, size: CGSize, appearance: NSAppearance?) -> CGImage? {
        let scale = 2
        let width = Int(size.width) * scale
        let height = Int(size.height) * scale
        guard let layer = host.layer, let appearance, let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(), let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let root = CALayer()
        root.anchorPoint = .zero
        root.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        root.sublayerTransform = CATransform3DMakeScale(CGFloat(scale), CGFloat(scale), 1)
        appearance.performAsCurrentDrawingAppearance {
            root.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
        root.addSublayer(layer)
        let renderer = CARenderer(
            mtlTexture: texture, options: [kCARendererColorSpace: space, kCARendererMetalCommandQueue: queue])
        renderer.layer = root
        renderer.bounds = root.bounds
        // The renderer draws what was committed.
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        // The queue runs in order: once this buffer is done, so is the render.
        guard let done = queue.makeCommandBuffer() else { return nil }
        done.commit()
        done.waitUntilCompleted()
        let rowBytes = width * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * height)
        texture.getBytes(&pixels, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // The texture's first row is the bottom of the layers.
        var rows = Data(capacity: pixels.count)
        for row in (0..<height).reversed() {
            rows.append(contentsOf: pixels[(row * rowBytes)..<((row + 1) * rowBytes)])
        }
        guard let provider = CGDataProvider(data: rows as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    @MainActor
    final class HostQueue {
        var views: [NSView] = []

        func next() -> NSView {
            views.isEmpty ? NSView() : views.removeFirst()
        }
    }
}

// Synthetic fixtures keep personal data out of screenshots.
@MainActor
enum LibraryFixtures {
    static let gib: UInt64 = 1 << 30

    static func configuration(
        _ name: String, system: GuestOperatingSystem, display: Bool, ephemeral: Bool = false
    ) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: 4, memorySize: 8 * gib, diskSize: 64 * gib, network: nil,
            display: display ? DisplaySpec(width: 1920, height: 1080) : nil, account: GuestAccount(user: "ana"),
            isEphemeral: ephemeral)
    }

    static func machine(
        _ name: String, _ system: GuestOperatingSystem, _ state: VirtualMachineState, display: Bool = true,
        ephemeral: Bool = false, inLibrary: Bool = true, control: ControlSummary? = nil
    ) -> ListedMachine {
        let configuration = configuration(name, system: system, display: display, ephemeral: ephemeral)
        let status = VirtualMachineStatus(
            id: configuration.id, name: name, hostName: inLibrary ? configuration.hostName : nil, state: state,
            workerProcessIdentifier: state.isFinal ? nil : 4242, control: control)
        return ListedMachine(status: status, configuration: inLibrary ? configuration : nil)
    }

    static func items() -> [LibraryEntry] {
        let agent = ControlSummary(holder: "Claude Code", name: "Claude Code", isPaused: false)
        let machines = [
            machine("Ubuntu", .linux, .running, display: false, control: agent),
            machine("Windows 11", .windows, .stopped),
            machine("macOS for Xcode", .macOS, .suspended),
            machine("Máy ảo của tôi", .linux, .failed),
            machine("ubuntu-run-3f2a91c4", .linux, .running, display: false, ephemeral: true),
            machine("ci-runner", .linux, .running, display: false, inLibrary: false),
        ]
        let request = MachineRequest(
            name: "Fedora", image: "fedora-44", cpuCount: 2, memorySize: 4 * gib, diskSize: 32 * gib)
        let creation = CreationStatus(
            creation: MachineCreation(request: request),
            state: .inProgress(step: .downloading(received: 34 * gib / 100, total: gib), job: nil))
        return LibraryEntry.items(
            from: LibraryListing(machines: machines, creations: [creation]), templates: MachineTemplate.catalog())
    }

    static func macs() -> [RemoteMacsModel.Mac] {
        let agent = ControlSummary(holder: "Codex", name: "Codex", isPaused: false)
        return [
            RemoteMacsModel.Mac(
                id: RemoteDeviceID(), name: "Mac mini", reachable: true,
                machines: [
                    RemoteMachine(id: VirtualMachineID(), name: "build-linux", state: .running, system: .linux),
                    RemoteMachine(
                        id: VirtualMachineID(), name: "win-test", state: .running, system: .windows, control: agent),
                    RemoteMachine(id: VirtualMachineID(), name: "sonoma", state: .stopped, system: .macOS),
                ], problem: nil),
            RemoteMacsModel.Mac(
                id: RemoteDeviceID(), name: "Studio", reachable: false,
                machines: [RemoteMachine(id: VirtualMachineID(), name: "tahoe", state: .stopped, system: .macOS)],
                problem: "It did not answer on the network."),
        ]
    }
}

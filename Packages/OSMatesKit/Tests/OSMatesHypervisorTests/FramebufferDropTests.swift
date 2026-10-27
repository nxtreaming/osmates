import AppKit
import CoreGraphics
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing
import UniformTypeIdentifiers

@testable import OSMatesHypervisor

// The pixel of the display under a drop or the person's pointer on its window, where the frame shows letterboxed and
// the view's y grows upwards, the wheel's notches from the Mac's scrolling, the promise of a file dragged off it, and
// the engine handing the person's input to the runner (ADR-0043).
@Suite struct FramebufferDropTests {
    @MainActor final class Presented {
        var view: FramebufferView?
        var keys: (@Sendable (KeyTransition) -> Void)?
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func handsTheWindowsInputToTheRunnerInOrder() async throws {
        let presented = Presented()
        let engine = HypervisorEngine(
            presentDisplay: { view, _, keys in
                presented.view = view as? FramebufferView
                presented.keys = keys
            },
            bindNetwork: { _, _ in throw HypervisorError.unsupported("a network") },
            connectGuestAgent: { _, _ in throw HypervisorError.unsupported("a guest agent") },
            makeFileServer: {
                HypervisorEngine.FileServer(
                    maximumRequest: 1 << 16, maximumReply: 1 << 16, handle: { _, _ in 0 }, endSession: {},
                    setShares: { shares, _ in shares.map { ShareStatus(share: $0) } }, saveSession: { Data() },
                    restoreSession: { _ in })
            },
            dropFiles: { _, _ in }, dragOut: HypervisorEngine.DragOut(take: { _ in [] }, copy: { _, _ in }),
            powerSource: HypervisorEngine.PowerSource(battery: { nil }, onChange: { _ in }),
            diskImages: FakeDiskImageCopier(), consoleLogs: FakeConsoleLogs(), engineRevision: nil)
        let boot = FirmwareBoot(
            code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram.bin"), processor: .standard)
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 1, memorySize: 64 << 20, boot: .firmware(boot), disks: [],
            display: DisplaySpec(width: 1600, height: 1000), guestSystem: .windows)
        let machine = try await engine.makeMachine(for: spec, sharedNetwork: nil)
        let view = try #require(presented.view)
        let keys = try #require(presented.keys)
        let actions: [InputAction] = [
            .keyDown(.control), .move(to: DisplayPoint(x: 5, y: 6)), .buttonDown(.left, at: DisplayPoint(x: 5, y: 6)),
            .scroll(at: DisplayPoint(x: 5, y: 6), deltaX: 0, deltaY: -1, modifiers: []), .keyUp(.control),
        ]

        // The router's keys and the view's pointer, in the order the window sent them.
        keys(.down(.control))
        for action in actions.dropFirst().dropLast() {
            view.input(action)
        }
        keys(.up(.control))

        var handed: [InputAction] = []
        for await action in machine.windowInputs.prefix(actions.count) {
            handed.append(action)
        }
        #expect(handed == actions)
    }

    // A receiver of the promise in another app has AppKit ask for the queue to write the file from on a queue of File
    // Coordination's, where a check of the main actor would end the worker. The name is asked for the same way.
    @Test(.timeLimit(.minutes(1))) @MainActor func promisesAFileOffTheMainThread() async {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        defer { memory.deallocate() }
        let display = MachineDisplay(ramfb: Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: memory)))
        let view = FramebufferView(display: display, input: { _ in })
        let provider = NSFilePromiseProvider(fileType: UTType.plainText.identifier, delegate: view)
        provider.userInfo = DraggedFile(
            name: "notes.txt", isFolder: false,
            source: .guest(GuestDraggedFile(path: #"C:\Users\dat\notes.txt"#, isFolder: false, count: 1, bytes: 5)))
        nonisolated(unsafe) let delegate = view
        nonisolated(unsafe) let promise = provider
        let (name, queue) = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let name = delegate.perform(
                    #selector(NSFilePromiseProviderDelegate.filePromiseProvider(_:fileNameForType:)), with: promise,
                    with: UTType.plainText.identifier)
                let queue = delegate.perform(
                    #selector(NSFilePromiseProviderDelegate.operationQueue(for:)), with: promise)
                continuation.resume(
                    returning: (
                        name?.takeUnretainedValue() as? String,
                        (queue?.takeUnretainedValue() as? OperationQueue).map(ObjectIdentifier.init)
                    ))
            }
        }
        #expect(name == "notes.txt")
        #expect(queue != nil && queue != ObjectIdentifier(OperationQueue.main), "a queue of the view's own")
    }

    // A 1600 x 1000 display in a 1000 x 1000 view: scale 0.625, bars of 187.5 above and below.
    @Test func findsThePixelBetweenTheBarsAbove() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        func pixel(_ x: CGFloat, _ y: CGFloat) -> DisplayPoint? {
            FramebufferView.pixel(at: CGPoint(x: x, y: y), in: bounds, width: 1600, height: 1000)
        }
        #expect(pixel(0.1, 812.4) == DisplayPoint(x: 0, y: 0), "the top left corner")
        #expect(pixel(999.9, 187.6) == DisplayPoint(x: 1599, y: 999), "the bottom right corner")
        #expect(pixel(500, 500) == DisplayPoint(x: 800, y: 500))
        #expect(pixel(500, 900) == nil && pixel(500, 100) == nil, "on the bars")
        #expect(pixel(-1, 500) == nil && pixel(1000, 500) == nil, "off the view")
    }

    // A 1000 x 1600 display in a 1000 x 1000 view: scale 0.625, bars of 187.5 on either side.
    @Test func findsThePixelBetweenTheBarsAside() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        func pixel(_ x: CGFloat, _ y: CGFloat) -> DisplayPoint? {
            FramebufferView.pixel(at: CGPoint(x: x, y: y), in: bounds, width: 1000, height: 1600)
        }
        #expect(pixel(187.6, 999.9) == DisplayPoint(x: 0, y: 0))
        #expect(pixel(812.4, 0.1) == DisplayPoint(x: 999, y: 1599))
        #expect(pixel(100, 500) == nil && pixel(900, 500) == nil, "on the bars")
    }

    @Test func findsNoPixelWithoutADisplay() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        #expect(FramebufferView.pixel(at: CGPoint(x: 10, y: 10), in: bounds, width: 0, height: 600) == nil)
        #expect(FramebufferView.pixel(at: .zero, in: .zero, width: 800, height: 600) == nil)
    }

    // A drag that leaves the frame keeps the guest's pointer at the display's edge.
    @Test func findsTheNearestPixelOffTheFrame() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        func nearest(_ x: CGFloat, _ y: CGFloat) -> DisplayPoint? {
            FramebufferView.nearestPixel(at: CGPoint(x: x, y: y), in: bounds, width: 1600, height: 1000)
        }
        #expect(nearest(500, 500) == DisplayPoint(x: 800, y: 500), "on the frame, the pixel there")
        #expect(nearest(500, 950) == DisplayPoint(x: 800, y: 0), "on the bar above")
        #expect(nearest(500, 20) == DisplayPoint(x: 800, y: 999), "on the bar below")
        #expect(nearest(-300, 500) == DisplayPoint(x: 0, y: 500), "off the view's left")
        #expect(nearest(5000, -5000) == DisplayPoint(x: 1599, y: 999), "far off a corner")
        #expect(FramebufferView.nearestPixel(at: .zero, in: .zero, width: 1600, height: 1000) == nil)
    }

    @Test func placesTheFrameBetweenTheBars() {
        let frame = FramebufferView.frame(of: 1600, 1000, in: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        #expect(frame == CGRect(x: 0, y: 187.5, width: 1000, height: 625))
        #expect(FramebufferView.frame(of: 0, 1000, in: CGRect(x: 0, y: 0, width: 10, height: 10)) == nil)
    }

    // A mouse wheel's line is a notch; a trackpad's points make one every 40, the rest waiting for the next scroll.
    // AppKit's deltas move the content: up is positive, and turns the wheel up, which is negative.
    @Test func turnsScrollingIntoNotches() {
        var wheel = ScrollNotches()
        #expect(wheel.add(deltaX: 0, deltaY: 1, isPrecise: false) == (0, -1), "a line up")
        #expect(wheel.add(deltaX: 0, deltaY: -3, isPrecise: false) == (0, 3), "three lines down")
        #expect(wheel.add(deltaX: 0, deltaY: 0.4, isPrecise: false) == (0, 0))
        #expect(wheel.add(deltaX: 0, deltaY: 0.7, isPrecise: false) == (0, -1), "parts of a line add up")

        var trackpad = ScrollNotches()
        #expect(trackpad.add(deltaX: 0, deltaY: -25, isPrecise: true) == (0, 0))
        #expect(trackpad.add(deltaX: 0, deltaY: -25, isPrecise: true) == (0, 1))
        #expect(trackpad.add(deltaX: 90, deltaY: 0, isPrecise: true) == (-2, 0), "to the left")
    }
}

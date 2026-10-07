// Probe S1 follow-up: does capturing the machine's view stay correct while its window changes size? Compares the
// source rectangle taken from AppKit's window frame (as DisplayCapture did) with one taken from the window server's
// frame in SCShareableContent, during animated resizes and zooms, by locating the test pattern's yellow square.
//
// Usage: capture-during-resize <test guest directory> <work directory>
import AppKit
import ScreenCaptureKit
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
let guest = URL(filePath: CommandLine.arguments[1])
let work = URL(filePath: CommandLine.arguments[2])
let log = work.appending(path: "console.log")
let guestWidth = 1024, guestHeight = 768
let expected = CGRect(x: 200, y: 100, width: 100, height: 100)

@MainActor final class Probe {
    var vm: VZVirtualMachine!
    var window: NSWindow!
    var view: VZVirtualMachineView!

    func build() throws {
        let c = VZVirtualMachineConfiguration()
        c.cpuCount = 2
        c.memorySize = 1 << 30
        c.platform = VZGenericPlatformConfiguration()
        let boot = VZLinuxBootLoader(kernelURL: guest.appending(path: "Image"))
        boot.initialRamdiskURL = guest.appending(path: "initramfs.cpio.gz")
        boot.commandLine = "console=hvc0"
        c.bootLoader = boot
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: guestWidth, heightInPixels: guestHeight)]
        c.graphicsDevices = [graphics]
        c.keyboards = [VZUSBKeyboardConfiguration()]
        c.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        try Data().write(to: log)
        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: log))
        c.serialPorts = [console]
        try c.validate()
        vm = VZVirtualMachine(configuration: c)
        window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: guestWidth, height: guestHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "capture-during-resize"
        window.isReleasedWhenClosed = false
        window.contentAspectRatio = NSSize(width: guestWidth, height: guestHeight)
        view = VZVirtualMachineView()
        view.virtualMachine = vm
        view.automaticallyReconfiguresDisplay = false
        window.contentView = view
        window.orderFront(nil)
    }

    /// The source rectangle from AppKit's frame of the window and the view.
    func appKitRect() -> CGRect {
        let frame = view.convert(view.bounds, to: nil)
        return CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// The source rectangle from the window server's frame: everything below the title bar.
    func serverRect(_ shareable: SCWindow) -> CGRect {
        let titleBar = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        return CGRect(x: 0, y: titleBar, width: shareable.frame.width, height: shareable.frame.height - titleBar)
    }

    func capture(serverFrame: Bool, scalesToFit: Bool = false) async throws -> (CGImage, CGRect, CGSize) {
        let content = try await SCShareableContent.currentProcess
        let shareable = content.windows.first { $0.windowID == CGWindowID(window.windowNumber) }!
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = serverFrame ? serverRect(shareable) : appKitRect()
        configuration.width = guestWidth
        configuration.height = guestHeight
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.scalesToFit = scalesToFit
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration)
        return (image, configuration.sourceRect, shareable.frame.size)
    }

    /// The bounding box of the yellow square (red > 200, green > 170, blue < 60).
    func marker(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i] > 200 && pixels[i + 1] > 170 && pixels[i + 2] < 60 {
                    minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
                }
            }
        }
        return maxX < 0 ? nil : CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    func isRight(_ rect: CGRect?) -> Bool {
        guard let rect else { return false }
        return abs(rect.minX - expected.minX) <= 2 && abs(rect.minY - expected.minY) <= 2
            && abs(rect.width - expected.width) <= 3 && abs(rect.height - expected.height) <= 3
    }

    /// Captures with both methods, alternating, until `done` returns true.
    func captureWhile(_ label: String, until done: () -> Bool) async throws {
        var right = [false: 0, true: 0], wrong = [false: 0, true: 0]
        var serverFrame = false
        var examples: [String] = []
        while !done() {
            let (image, source, server) = try await capture(serverFrame: serverFrame)
            let found = marker(image)
            if isRight(found) {
                right[serverFrame, default: 0] += 1
            } else {
                wrong[serverFrame, default: 0] += 1
                if examples.count < 4 {
                    examples.append(
                        "\(serverFrame ? "server" : "appkit") source \(source.size) server window \(server) "
                            + "appkit window \(window.frame.size) marker \(found.map { "\($0)" } ?? "none")")
                }
            }
            serverFrame.toggle()
        }
        print("\(label): AppKit frame \(right[false]!) right, \(wrong[false]!) wrong; "
            + "server frame \(right[true]!) right, \(wrong[true]!) wrong")
        for example in examples { print("  " + example) }
    }

    func run() async throws {
        try build()
        try await vm.start()
        while !((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("OSMATES-TEST-GUEST display") {
            try await Task.sleep(for: .milliseconds(200))
        }
        try await Task.sleep(for: .seconds(1))
        try await captureWhile("still, full size", until: counter(10))

        // A window with fewer pixels than the guest display: SCStreamConfiguration.scalesToFit is false by default,
        // and then the output "only scales down".
        let small = NSSize(width: Double(guestWidth) * 0.4, height: Double(guestHeight) * 0.4)
        window.setFrame(window.frameRect(forContentRect: NSRect(origin: window.frame.origin, size: small)), display: true)
        try await Task.sleep(for: .seconds(1))
        for scalesToFit in [false, true] {
            let (image, _, server) = try await capture(serverFrame: false, scalesToFit: scalesToFit)
            print("window \(server) points at scale \(window.backingScaleFactor), scalesToFit \(scalesToFit): "
                + "marker \(marker(image).map { "\($0)" } ?? "none"), right: \(isRight(marker(image)))")
        }
        let full = NSSize(width: guestWidth, height: guestHeight)
        window.setFrame(window.frameRect(forContentRect: NSRect(origin: window.frame.origin, size: full)), display: true)
        try await Task.sleep(for: .seconds(1))

        for (label, scale) in [("animated shrink to half", 0.5), ("animated grow to 1.5x", 1.5), ("animated back", 1.0)] {
            let size = NSSize(width: Double(guestWidth) * scale, height: Double(guestHeight) * scale)
            let target = window.frameRect(forContentRect: NSRect(origin: window.frame.origin, size: size))
            var finished = false
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 1.0
                window.animator().setFrame(target, display: true)
            }, completionHandler: { finished = true })
            try await captureWhile(label) { finished }
            try await captureWhile("still after \(label)", until: counter(6))
        }

        for label in ["zoom", "unzoom"] {
            let start = ContinuousClock.now
            window.zoom(nil)
            try await captureWhile(label) { ContinuousClock.now - start > .seconds(1) }
        }
        exit(0)
    }

    func counter(_ count: Int) -> () -> Bool {
        var remaining = count
        return {
            remaining -= 1
            return remaining < 0
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    do { try await Probe().run() } catch {
        print("error: \(error)")
        exit(1)
    }
}
app.run()

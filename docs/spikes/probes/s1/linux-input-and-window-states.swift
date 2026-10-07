// Probe S1: keyboard, pointer and scroll input into a Linux guest through VZVirtualMachineView, checked with
// evtest in the guest; and ScreenCaptureKit capture of the worker's own window, checked against the guest's
// test pattern.
import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
let guest = URL(filePath: CommandLine.arguments[1])
let work = URL(filePath: CommandLine.arguments[2])
let windowScale = Double(CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "1") ?? 1  // points per guest pixel
let log = work.appending(path: "console.log")
let guestWidth = 1024, guestHeight = 768

func say(_ text: String) { print(String(format: "[%7.2f] ", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 10000)) + text) }

func consoleLines() -> [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
}

@MainActor final class Probe: NSObject, VZVirtualMachineDelegate {
    var vm: VZVirtualMachine!
    var window: NSWindow!
    var view: VZVirtualMachineView!
    var consoleMark = 0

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
        console.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: try FileHandle(forWritingTo: log))
        c.serialPorts = [console]
        try c.validate()
        vm = VZVirtualMachine(configuration: c)
        vm.delegate = self
        let size = NSSize(width: Double(guestWidth) * windowScale, height: Double(guestHeight) * windowScale)
        window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.title = "S1 probe"
        window.isReleasedWhenClosed = false
        view = VZVirtualMachineView()
        view.virtualMachine = vm
        view.automaticallyReconfiguresDisplay = false
        window.contentView = view
        window.orderFront(nil)
        window.makeFirstResponder(view)
        say("window \(size) points, backing scale \(window.backingScaleFactor), view flipped=\(view.isFlipped)")
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) { print("guest stopped") }

    func sleep(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    /// Console lines added since the last call.
    func newLines() -> [String] {
        let lines = consoleLines()
        defer { consoleMark = lines.count }
        return Array(lines.dropFirst(consoleMark))
    }

    func events(_ lines: [String]) -> [String] {
        lines.filter { $0.hasPrefix("Event: time") && !$0.contains("SYN_REPORT") && !$0.contains("EV_MSC") }
            .map { $0.replacingOccurrences(of: #"Event: time [0-9.]+, "#, with: "", options: .regularExpression) }
    }

    // MARK: Keyboard

    func keyEvent(_ type: NSEvent.EventType, code: UInt16, characters: String) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    func press(code: UInt16, characters: String, viaWindow: Bool) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = keyEvent(type, code: code, characters: characters) else { say("no key event"); continue }
            if viaWindow { window.sendEvent(event) } else if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
    }

    // MARK: Pointer

    /// The window location of a guest pixel, assuming the view fills the window and maps its bounds to the guest display.
    func windowPoint(guestX: Double, guestY: Double) -> NSPoint {
        let bounds = view.bounds
        let x = guestX / Double(guestWidth) * bounds.width
        let yFromTop = guestY / Double(guestHeight) * bounds.height
        return view.convert(NSPoint(x: x, y: view.isFlipped ? yFromTop : bounds.height - yFromTop), to: nil)
    }

    func mouse(_ type: NSEvent.EventType, at point: NSPoint, viaWindow: Bool) {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0) else { say("no mouse event"); return }
        if viaWindow { window.sendEvent(event); return }
        switch type {
        case .mouseMoved: view.mouseMoved(with: event)
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: break
        }
    }

    func scroll(lines: Int32, at point: NSPoint, viaWindow: Bool) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else { say("no scroll event"); return }
        cg.location = window.convertPoint(toScreen: point)
        guard let event = NSEvent(cgEvent: cg) else { say("no NSEvent for scroll"); return }
        if viaWindow { window.sendEvent(event) } else { view.scrollWheel(with: event) }
    }

    // MARK: Capture

    func capture(_ name: String) async -> (width: Int, height: Int, marker: CGRect?)? {
        do {
            let content = try await SCShareableContent.currentProcess
            guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { say("\(name): window not shareable"); return nil }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let started = ContinuousClock.now
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let elapsed = ContinuousClock.now - started
            let url = work.appending(path: "\(name).png")
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) { CGImageDestinationAddImage(destination, image, nil); CGImageDestinationFinalize(destination) }
            let marker = findMarker(image)
            say("\(name): \(image.width)x\(image.height) in \(elapsed), contentRect \(filter.contentRect) scale \(filter.pointPixelScale), marker \(marker.map { "\($0)" } ?? "not found")")
            return (image.width, image.height, marker)
        } catch {
            say("\(name): capture failed: \(error)")
            return nil
        }
    }

    /// Bounding box of the yellow test-pattern square (red > 200, green > 170, blue < 60).
    func findMarker(_ image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<height { for x in 0..<width {
            let i = (y * width + x) * 4
            if pixels[i] > 200 && pixels[i + 1] > 170 && pixels[i + 2] < 60 { minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y) }
        } }
        return maxX < 0 ? nil : CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    func run() async {
        do { try build(); try await vm.start() } catch { say("setup failed: \(error)"); exit(2) }
        for _ in 0..<30 where !consoleLines().contains(where: { $0.contains("OSMATES-TEST-GUEST display") }) { await sleep(1) }
        await sleep(3)
        let boot = newLines()
        for line in boot where line.contains("OSMATES-TEST-GUEST") || line.contains("Input device name") || line.contains("ABS_X") || line.contains("ABS_Y") { say("guest: \(line.trimmingCharacters(in: .whitespaces))") }

        _ = await capture("visible")

        say("--- keyboard A via view.keyDown/keyUp")
        press(code: 0, characters: "a", viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }
        say("--- keyboard B via window.sendEvent")
        press(code: 11, characters: "b", viaWindow: true); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }

        let target = windowPoint(guestX: 250, guestY: 150)
        say("--- pointer: move + click at guest (250,150) = window \(target), via view methods")
        mouse(.mouseMoved, at: target, viaWindow: false); await sleep(0.5)
        mouse(.leftMouseDown, at: target, viaWindow: false); await sleep(0.2)
        mouse(.leftMouseUp, at: target, viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }

        let target2 = windowPoint(guestX: 768, guestY: 576)
        say("--- pointer: move + click at guest (768,576) = window \(target2), via window.sendEvent")
        mouse(.mouseMoved, at: target2, viaWindow: true); await sleep(0.5)
        mouse(.leftMouseDown, at: target2, viaWindow: true); await sleep(0.2)
        mouse(.leftMouseUp, at: target2, viaWindow: true); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }

        say("--- drag from guest (100,100) to (300,300) via view methods")
        mouse(.leftMouseDown, at: windowPoint(guestX: 100, guestY: 100), viaWindow: false); await sleep(0.2)
        mouse(.leftMouseDragged, at: windowPoint(guestX: 200, guestY: 200), viaWindow: false); await sleep(0.2)
        mouse(.leftMouseDragged, at: windowPoint(guestX: 300, guestY: 300), viaWindow: false); await sleep(0.2)
        mouse(.leftMouseUp, at: windowPoint(guestX: 300, guestY: 300), viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }

        say("--- scroll 3 lines via view.scrollWheel")
        scroll(lines: 3, at: target, viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }
        say("--- scroll -2 lines via window.sendEvent")
        scroll(lines: -2, at: target, viaWindow: true); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }

        say("--- window ordered out: key C and click at guest (250,150) via view methods")
        window.orderOut(nil); await sleep(1)
        press(code: 8, characters: "c", viaWindow: false); await sleep(0.5)
        mouse(.mouseMoved, at: target, viaWindow: false); await sleep(0.3)
        mouse(.leftMouseDown, at: target, viaWindow: false); await sleep(0.2)
        mouse(.leftMouseUp, at: target, viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }
        _ = await capture("ordered-out")

        say("--- window minimised: key D")
        window.orderFront(nil); await sleep(0.5)
        window.miniaturize(nil); await sleep(1.5)
        press(code: 2, characters: "d", viaWindow: false); await sleep(1)
        for line in events(newLines()) { say("guest: \(line)") }
        _ = await capture("minimised")
        window.deminiaturize(nil); await sleep(1)

        try? await vm.stop()
        say("done")
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in await Probe().run() }
DispatchQueue.main.asyncAfter(deadline: .now() + 180) { print("timeout"); exit(3) }
app.run()

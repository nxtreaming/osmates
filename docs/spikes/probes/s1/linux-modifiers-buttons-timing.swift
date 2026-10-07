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
        var lines = consoleLines()
        if !lines.isEmpty { lines.removeLast() }  // the last line may still be incomplete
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

    func scrollVariant(_ label: String, units: CGScrollEventUnit, wheel1: Int32, wheel2: Int32 = 0, continuous: Bool = false, phase: Int64? = nil, at point: NSPoint) async {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: wheel1, wheel2: wheel2, wheel3: 0) else { return }
        cg.location = window.convertPoint(toScreen: point)
        if continuous { cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1) }
        if let phase { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
        guard let event = NSEvent(cgEvent: cg) else { return }
        view.scrollWheel(with: event)
        await sleep(0.8)
        let got = events(newLines())
        say("scroll \(label): deltaY=\(event.deltaY) scrollingDeltaY=\(event.scrollingDeltaY) precise=\(event.hasPreciseScrollingDeltas) phase=\(event.phase.rawValue) -> \(got.isEmpty ? ["nothing"] : got)")
    }

    func capture(_ name: String, cropToView: Bool) async {
        do {
            let content = try await SCShareableContent.currentProcess
            guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { say("\(name): window not shareable (count \(content.windows.count))"); return }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let configuration = SCStreamConfiguration()
            if cropToView {
                // The view's frame in the window, top-left origin, in points.
                let frame = view.convert(view.bounds, to: nil)
                let windowHeight = window.frame.height
                configuration.sourceRect = CGRect(x: frame.minX, y: windowHeight - frame.maxY, width: frame.width, height: frame.height)
                configuration.width = guestWidth
                configuration.height = guestHeight
            } else {
                configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
                configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            }
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let url = work.appending(path: "\(name).png")
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) { CGImageDestinationAddImage(destination, image, nil); CGImageDestinationFinalize(destination) }
            say("\(name): \(image.width)x\(image.height) sourceRect \(configuration.sourceRect) marker \(findMarker(image).map { "\($0)" } ?? "not found")")
        } catch { say("\(name): capture failed: \(error)") }
    }

    func flags(_ flags: NSEvent.ModifierFlags, code: UInt16) {
        guard let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) else { say("no flags event"); return }
        view.flagsChanged(with: event)
    }

    func key(code: UInt16, characters: String, flags: NSEvent.ModifierFlags) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code) else { continue }
            if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
    }

    func report(_ label: String) async {
        await sleep(1.2)
        let got = events(newLines()).filter { $0.contains("EV_KEY") }.map { $0.replacingOccurrences(of: "type 1 (EV_KEY), code ", with: "") }
        say("\(label) -> \(got.isEmpty ? ["nothing"] : got)")
    }

    func cgMouse(_ type: CGEventType, button: CGMouseButton, at point: NSPoint) {
        guard let cg = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: window.convertPoint(toScreen: point), mouseButton: button), let event = NSEvent(cgEvent: cg) else { say("no cg mouse"); return }
        switch type {
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .otherMouseDown: view.otherMouseDown(with: event)
        case .otherMouseUp: view.otherMouseUp(with: event)
        default: break
        }
        if type == .rightMouseDown || type == .otherMouseDown { say("  \(type.rawValue) buttonNumber=\(event.buttonNumber)") }
    }

    func run() async {
        do { try build(); try await vm.start() } catch { say("setup failed: \(error)"); exit(2) }
        for _ in 0..<30 where !consoleLines().contains(where: { $0.contains("OSMATES-TEST-GUEST display") }) { await sleep(1) }
        await sleep(3)
        _ = newLines()
        let leftShift = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x02)
        let leftControl = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x01)
        let leftCommand = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x08)
        let leftOption = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)

        flags(leftShift, code: 56); key(code: 0, characters: "A", flags: leftShift); flags(NSEvent.ModifierFlags(rawValue: 0x100), code: 56)
        await report("(a) flagsChanged with device bits: shift+a")

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true) {
            down.type = .flagsChanged; down.flags = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x02)
            if let event = NSEvent(cgEvent: down) { view.flagsChanged(with: event); say("  cg flags event type=\(event.type.rawValue) flags=\(String(event.modifierFlags.rawValue, radix: 16))") }
        }
        key(code: 0, characters: "A", flags: leftShift)
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: false) {
            up.type = .flagsChanged; up.flags = CGEventFlags(rawValue: 0x100)
            if let event = NSEvent(cgEvent: up) { view.flagsChanged(with: event) }
        }
        await report("(b) CGEvent flagsChanged: shift+a")

        flags(leftControl, code: 59); key(code: 8, characters: "c", flags: leftControl); flags(NSEvent.ModifierFlags(rawValue: 0x100), code: 59)
        await report("(a) control+c")
        flags(leftCommand, code: 55); key(code: 12, characters: "q", flags: leftCommand); flags(NSEvent.ModifierFlags(rawValue: 0x100), code: 55)
        await report("(a) command+q")
        flags(leftOption, code: 58); key(code: 9, characters: "v", flags: leftOption); flags(NSEvent.ModifierFlags(rawValue: 0x100), code: 58)
        await report("(a) option+v")

        let target = windowPoint(guestX: 250, guestY: 150)
        cgMouse(.rightMouseDown, button: .right, at: target); await sleep(0.05); cgMouse(.rightMouseUp, button: .right, at: target)
        await report("right click via CGEvent")
        cgMouse(.otherMouseDown, button: .center, at: target); await sleep(0.05); cgMouse(.otherMouseUp, button: .center, at: target)
        await report("middle click via CGEvent")

        for delay in [0.0, 0.005, 0.01, 0.02, 0.04] {
            for _ in 0..<6 { key(code: 0, characters: "a", flags: []); if delay > 0 { await sleep(delay) } }
            await report("6 x 'a' with \(delay) s between presses")
        }
        for delay in [0.0, 0.005, 0.01] {
            for _ in 0..<6 {
                if let d = keyEvent(.keyDown, code: 0, characters: "a") { view.keyDown(with: d) }
                if delay > 0 { await sleep(delay) }
                if let u = keyEvent(.keyUp, code: 0, characters: "a") { view.keyUp(with: u) }
                if delay > 0 { await sleep(delay) }
            }
            await report("6 x 'a' with \(delay) s after down and after up")
        }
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

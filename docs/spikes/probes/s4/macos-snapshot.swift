// Probe S1 (macOS guest): install macOS 27 from an IPSW, provision a user with automatic login and SSH, and
// check that keyboard, pointer and scroll input sent to VZVirtualMachineView reaches the guest.
//
// Usage: macos-probe install <ipsw> <bundle>
//        macos-probe run <bundle> trackpad|usb
import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
func say(_ text: String) { print(String(format: "[%8.1f] ", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 100000)) + text) }

let arguments = CommandLine.arguments
let mode = arguments[1]
let bundle = URL(filePath: arguments[mode == "install" ? 3 : 2])
let displayWidth = 1440, displayHeight = 900

struct Bundle {
    let root: URL
    var disk: URL { root.appending(path: "disk.img") }
    var auxiliary: URL { root.appending(path: "auxiliary.bin") }
    var hardwareModel: URL { root.appending(path: "hardware-model.bin") }
    var machineIdentifier: URL { root.appending(path: "machine-identifier.bin") }
    var macAddress: URL { root.appending(path: "mac-address.txt") }
    var provisioned: URL { root.appending(path: "provisioned") }
}
let files = Bundle(root: bundle)

@MainActor final class Probe: NSObject, VZVirtualMachineDelegate {
    var vm: VZVirtualMachine!
    var window: NSWindow!
    var view: VZVirtualMachineView!
    var progressObservation: NSKeyValueObservation?

    func configuration(pointing: String) throws -> VZVirtualMachineConfiguration {
        guard let hardware = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: files.hardwareModel)),
              let identifier = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: files.machineIdentifier)),
              let mac = VZMACAddress(string: try String(contentsOf: files.macAddress, encoding: .utf8)) else { throw NSError(domain: "probe", code: 1) }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hardware
        platform.machineIdentifier = identifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: files.auxiliary)
        let c = VZVirtualMachineConfiguration()
        c.platform = platform
        c.bootLoader = VZMacOSBootLoader()
        c.cpuCount = 4
        c.memorySize = 8 << 30
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: displayWidth, heightInPixels: displayHeight, pixelsPerInch: 80)]
        c.graphicsDevices = [graphics]
        c.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: try VZDiskImageStorageDeviceAttachment(url: files.disk, readOnly: false))]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        network.macAddress = mac
        c.networkDevices = [network]
        c.keyboards = [VZMacKeyboardConfiguration()]
        c.pointingDevices = pointing == "usb" ? [VZUSBScreenCoordinatePointingDeviceConfiguration()] : [VZMacTrackpadConfiguration()]
        c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        try c.validate()
        return c
    }

    func install(ipsw: URL) async throws {
        say("loading \(ipsw.lastPathComponent)")
        let image = try await VZMacOSRestoreImage.image(from: ipsw)
        guard let requirements = image.mostFeaturefulSupportedConfiguration else { throw NSError(domain: "probe", code: 2) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try requirements.hardwareModel.dataRepresentation.write(to: files.hardwareModel)
        try VZMacMachineIdentifier().dataRepresentation.write(to: files.machineIdentifier)
        try VZMACAddress.randomLocallyAdministered().string.write(to: files.macAddress, atomically: true, encoding: .utf8)
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: files.auxiliary, hardwareModel: requirements.hardwareModel, options: [.allowOverwrite])
        FileManager.default.createFile(atPath: files.disk.path, contents: nil)
        let handle = try FileHandle(forWritingTo: files.disk)
        try handle.truncate(atOffset: 64 << 30)
        try handle.close()
        vm = VZVirtualMachine(configuration: try configuration(pointing: "trackpad"))
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: ipsw)
        var lastReported = -1
        progressObservation = installer.progress.observe(\.fractionCompleted) { progress, _ in
            let percent = Int(progress.fractionCompleted * 100)
            DispatchQueue.main.async { if percent / 10 != lastReported / 10 { lastReported = percent; say("install \(percent)%") } }
        }
        let started = ContinuousClock.now
        try await installer.install()
        say("installed in \(ContinuousClock.now - started)")
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) { print("guest stopped"); exit(0) }
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) { print("stopped with error \(error)"); exit(1) }

    func sleep(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    // MARK: SSH into the guest

    var guestAddress: String?
    let askpass = URL(filePath: FileManager.default.temporaryDirectory.appending(path: "osmates-askpass.sh").path)

    func lookUpAddress() -> String? {
        guard let leases = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8),
              let mac = try? String(contentsOf: files.macAddress, encoding: .utf8) else { return nil }
        // Leases list hardware addresses without leading zeros in each byte.
        let short = mac.split(separator: ":").map { String(Int($0, radix: 16) ?? 0, radix: 16) }.joined(separator: ":")
        for block in leases.components(separatedBy: "}") where block.contains("hw_address=1,\(short)") {
            if let line = block.split(separator: "\n").first(where: { $0.contains("ip_address=") }) { return String(line.split(separator: "=")[1]) }
        }
        return nil
    }

    @discardableResult
    func ssh(_ command: String, timeout: Int = 20) -> (status: Int32, output: String) {
        guard let address = guestAddress else { return (-1, "") }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ssh")
        process.arguments = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=5", "-o", "LogLevel=ERROR", "-o", "PreferredAuthentications=password", "-o", "NumberOfPasswordPrompts=1", "osmates@\(address)", command]
        process.environment = ["SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": "none", "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "\(error)") }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while process.isRunning && Date() < deadline { usleep(100_000) }
        if process.isRunning { process.terminate() }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Input

    func keyCode(for character: Character) -> (UInt16, Bool)? {
        let plain: [Character: UInt16] = ["a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,"q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,"6":22,"5":23,"=":24,"9":25,"7":26,"-":27,"8":28,"0":29,"]":30,"o":31,"u":32,"[":33,"i":34,"p":35,"l":37,"j":38,"'":39,"k":40,";":41,"\\":42,",":43,"/":44,"n":45,"m":46,".":47," ":49,"`":50]
        let shifted: [Character: Character] = ["!":"1","@":"2","#":"3","$":"4","%":"5","^":"6","&":"7","*":"8","(":"9",")":"0","_":"-","+":"=","{":"[","}":"]","|":"\\",":":";","\"":"'","<":",",">":".","?":"/","~":"`"]
        if character == "\n" { return (36, false) }
        if let code = plain[character] { return (code, false) }
        if character.isUppercase, let code = plain[Character(character.lowercased())] { return (code, true) }
        if let base = shifted[character], let code = plain[base] { return (code, true) }
        return nil
    }

    let shiftFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x02 | 0x100)
    let commandFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x08 | 0x100)
    let controlFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x01 | 0x100)
    let noFlags = NSEvent.ModifierFlags(rawValue: 0x100)

    func keyEvent(_ type: NSEvent.EventType, code: UInt16, flags: NSEvent.ModifierFlags, characters: String = "") -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    func press(code: UInt16, modifier: (flags: NSEvent.ModifierFlags, code: UInt16)?) async {
        if let modifier, let e = keyEvent(.flagsChanged, code: modifier.code, flags: modifier.flags) { view.flagsChanged(with: e) }
        let flags = modifier?.flags ?? noFlags
        if let e = keyEvent(.keyDown, code: code, flags: flags) { view.keyDown(with: e) }
        if let e = keyEvent(.keyUp, code: code, flags: flags) { view.keyUp(with: e) }
        if let modifier, let e = keyEvent(.flagsChanged, code: modifier.code, flags: noFlags) { view.flagsChanged(with: e) }
        await sleep(0.02)
    }

    func type(_ text: String) async {
        for character in text {
            guard let (code, shift) = keyCode(for: character) else { say("cannot type \(character)"); continue }
            await press(code: code, modifier: shift ? (shiftFlags, 56) : nil)
        }
    }

    func windowPoint(_ x: Double, _ y: Double) -> NSPoint {
        let bounds = view.bounds
        return view.convert(NSPoint(x: (x + 0.5) / Double(displayWidth) * bounds.width, y: bounds.height - (y + 0.5) / Double(displayHeight) * bounds.height), to: nil)
    }

    func mouse(_ type: NSEvent.EventType, button: Int, x: Double, y: Double) {
        guard let base = NSEvent.mouseEvent(with: type, location: windowPoint(x, y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) ? 1 : 0), let copy = base.cgEvent?.copy() else { return }
        copy.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        guard let event = NSEvent(cgEvent: copy) else { return }
        switch type {
        case .mouseMoved: view.mouseMoved(with: event)
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        case .rightMouseDown: view.rightMouseDown(with: event)
        case .rightMouseUp: view.rightMouseUp(with: event)
        case .otherMouseDown: view.otherMouseDown(with: event)
        case .otherMouseUp: view.otherMouseUp(with: event)
        default: break
        }
    }

    func click(button: Int, x: Double, y: Double) async {
        mouse(.mouseMoved, button: 0, x: x, y: y); await sleep(0.1)
        let (down, up): (NSEvent.EventType, NSEvent.EventType) = button == 0 ? (.leftMouseDown, .leftMouseUp) : button == 1 ? (.rightMouseDown, .rightMouseUp) : (.otherMouseDown, .otherMouseUp)
        mouse(down, button: button, x: x, y: y); await sleep(0.05)
        mouse(up, button: button, x: x, y: y); await sleep(0.3)
    }

    func scroll(lines: Int32) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg) else { return }
        view.scrollWheel(with: event)
    }

    func capture(_ name: String) async {
        do {
            let content = try await SCShareableContent.currentProcess
            guard let shareable = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else { say("capture: window not shareable"); return }
            let configuration = SCStreamConfiguration()
            let frame = view.convert(view.bounds, to: nil)
            configuration.sourceRect = CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
            configuration.width = displayWidth; configuration.height = displayHeight
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration)
            let url = bundle.appending(path: "\(name).png")
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) { CGImageDestinationAddImage(destination, image, nil); CGImageDestinationFinalize(destination) }
            say("capture \(name): \(image.width)x\(image.height) -> \(url.lastPathComponent)")
        } catch { say("capture failed: \(error)") }
    }

    func fullSync(_ url: URL) throws {
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    func clone(_ source: URL, to destination: URL) throws {
        try? FileManager.default.removeItem(at: destination)
        guard clonefile(source.path, destination.path, 0) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    func seconds(_ d: Duration) -> String { String(format: "%.2f s", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) }

    func run(pointing: String) async throws {
        try "#!/bin/sh\necho osmates-probe\n".write(to: askpass, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: askpass.path)
        let configuration = try self.configuration(pointing: pointing)
        try configuration.validateSaveRestoreSupport()
        vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: Double(displayWidth) / 2, height: Double(displayHeight) / 2), styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        view = VZVirtualMachineView()
        view.virtualMachine = vm
        window.contentView = view
        window.orderFront(nil)
        try await vm.start(options: VZMacOSVirtualMachineStartOptions())
        let started = ContinuousClock.now
        var lastReport = ContinuousClock.now
        while true {
            if guestAddress == nil { guestAddress = lookUpAddress() }
            let probe = guestAddress == nil ? (status: Int32(-1), output: "no address") : ssh("pgrep -x Dock")
            if probe.status == 0 { break }
            if ContinuousClock.now - lastReport > .seconds(30) {
                lastReport = ContinuousClock.now
                say("waiting: address \(guestAddress ?? "none"), state \(vm.state.rawValue), ssh \(probe.status) \(probe.output.prefix(120))")
                await capture("waiting")
            }
            if ContinuousClock.now - started > .seconds(300) { say("guest not up"); exit(4) }
            await sleep(5)
        }
        ssh("open -a Terminal; open -a TextEdit; open -a Notes")
        await sleep(30)
        say("guest up: \(ssh("sw_vers -productVersion").output); memory: \(ssh("vm_stat | sed -n '2p;3p;4p;13p'").output.replacingOccurrences(of: "\n", with: "; "))")
        let uptimeBefore = ssh("sysctl -n kern.boottime").output

        let snapshot = bundle.appending(path: "snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let state = snapshot.appending(path: "state.vzvmsave")
        var clock = ContinuousClock.now
        try await vm.pause()
        try await vm.saveMachineStateTo(url: state)
        let saved = ContinuousClock.now - clock
        clock = ContinuousClock.now
        try fullSync(files.disk)
        try clone(files.disk, to: snapshot.appending(path: "disk.img"))
        try clone(files.auxiliary, to: snapshot.appending(path: "auxiliary.bin"))
        let cloned = ContinuousClock.now - clock
        clock = ContinuousClock.now
        try await vm.resume()
        let resumed = ContinuousClock.now - clock
        let size = ((try? FileManager.default.attributesOfItem(atPath: state.path)[.size]) as? Int ?? 0) >> 20
        say("SNAPSHOT macOS: pause+save \(seconds(saved)) (\(size) MiB), fsync+clone disk and aux \(seconds(cloned)), resume \(seconds(resumed))")
        say("after resume, SSH: \(ssh("echo alive").output)")
        ssh("touch /tmp/after-snapshot")
        await sleep(10)

        clock = ContinuousClock.now
        try await vm.stop()
        try clone(snapshot.appending(path: "disk.img"), to: files.disk)
        try clone(snapshot.appending(path: "auxiliary.bin"), to: files.auxiliary)
        vm = VZVirtualMachine(configuration: try self.configuration(pointing: pointing))
        vm.delegate = self
        view.virtualMachine = vm
        try await vm.restoreMachineStateFrom(url: state)
        try await vm.resume()
        let reverted = ContinuousClock.now - clock
        say("REVERT macOS in \(seconds(reverted))")
        let afterRevert = ContinuousClock.now
        var reachable = false
        while ContinuousClock.now - afterRevert < .seconds(60) {
            if ssh("echo alive", timeout: 5).status == 0 { reachable = true; break }
            await sleep(1)
        }
        say("SSH after revert: \(reachable) after \(seconds(ContinuousClock.now - afterRevert)); same boot: \(ssh("sysctl -n kern.boottime").output == uptimeBefore); marker written after the snapshot is gone: \(ssh("test -e /tmp/after-snapshot && echo present || echo gone").output)")
        await capture("after-revert")
        ssh("echo osmates-probe | sudo -S shutdown -h now")
        await sleep(40)
        try? await vm.stop()
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    let probe = Probe()
    do {
        if mode == "install" { try await probe.install(ipsw: URL(filePath: arguments[2])); exit(0) }
        try await probe.run(pointing: arguments[3])
    } catch { say("failed: \(error)"); exit(2) }
}
app.run()

// Probe for vz-restore-display: which display and input devices of a Linux machine on Virtualization.framework let
// its saved state restore. A cloud image boots by UEFI with the devices a library machine has (disk and cidata seed
// on virtio block, NAT, entropy, virtio-fs device, vsock, virtio console). A heartbeat on hvc0 carries a marker kept in
// /dev/shm, the boot ID and the uptime, so the first console line after a resume tells a restored guest from a booted
// one. Evidence, not product code.
//
// probe validate
// probe prepare <work> <cloud disk.img>
// probe save <work> <variant> [WxH to resize to before the save]
// probe restore <work> <variant> <WxH of the new configuration> [start] [as=<variant whose devices to build>]
// probe cold <work> <variant> <seconds>
// Device variants include xhci alone, a USB disk and a virtio-input device made with VZCustomVirtioDevice. The
// heartbeat reports the guest's DRM mode and USB and input devices. The Rosetta variants add Rosetta for Linux's
// share after the virtio-fs device, as the worker does (ADR-0134).
import AppKit
import Darwin
import Foundation
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)
let launched = Date()
func say(_ text: String) { print(String(format: "[%7.2f] ", Date().timeIntervalSince(launched)) + text) }

struct ProbeError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

func describe(_ error: Error) -> String {
    if let probe = error as? ProbeError { return probe.description }
    let e = error as NSError
    var parts = ["\(e.domain) \(e.code): \(e.localizedDescription)"]
    if let reason = e.localizedFailureReason { parts.append("reason: \(reason)") }
    if let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError { parts.append("underlying: \(describe(underlying))") }
    let skipped: Set<String> = [NSUnderlyingErrorKey, NSLocalizedDescriptionKey, NSLocalizedFailureReasonErrorKey]
    let other = e.userInfo.filter { !skipped.contains($0.key) }
    if !other.isEmpty { parts.append("userInfo: \(other)") }
    return parts.joined(separator: "; ")
}

func clone(_ source: URL, to destination: URL) throws {
    try? FileManager.default.removeItem(at: destination)
    guard clonefile(source.path, destination.path, 0) == 0 else {
        throw ProbeError("clonefile \(source.path): \(String(cString: strerror(errno)))")
    }
}

func fullSync(_ url: URL) throws {
    let fd = open(url.path, O_RDWR)
    guard fd >= 0 else { throw ProbeError("open \(url.path): \(String(cString: strerror(errno)))") }
    defer { close(fd) }
    guard fcntl(fd, F_FULLFSYNC) == 0 else { throw ProbeError("F_FULLFSYNC \(url.path)") }
}

func fileSize(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int) ?? 0
}

struct Devices {
    var gpu = false
    var usbKeyboard = false
    var usbPointer = false
    var xhci = false
    var macInput = false
    var usbDisk = false
    var virtioInput = false
    var rosetta = false

    init(_ variant: String) throws {
        switch variant {
        case "none": break
        case "gpu": gpu = true
        case "usb": usbKeyboard = true; usbPointer = true
        case "usb-keyboard": usbKeyboard = true
        case "usb-pointer": usbPointer = true
        case "both": gpu = true; usbKeyboard = true; usbPointer = true
        case "both-xhci": gpu = true; usbKeyboard = true; usbPointer = true; xhci = true
        case "usb-xhci": usbKeyboard = true; usbPointer = true; xhci = true
        case "xhci": xhci = true
        case "gpu-mac": gpu = true; macInput = true
        case "usbdisk": usbDisk = true
        case "vinput": virtioInput = true
        case "gpu-vinput": gpu = true; virtioInput = true
        case "rosetta": rosetta = true
        case "both-rosetta": gpu = true; usbKeyboard = true; usbPointer = true; rosetta = true
        default: throw ProbeError("unknown variant \(variant)")
        }
    }
}

let allVariants = [
    "none", "gpu", "usb", "usb-keyboard", "usb-pointer", "both", "both-xhci", "usb-xhci", "xhci", "gpu-mac", "usbdisk",
    "vinput", "gpu-vinput", "rosetta", "both-rosetta",
]

struct Work {
    let root: URL
    var identifier: URL { root.appending(path: "machine-identifier.bin") }
    var mac: URL { root.appending(path: "mac.txt") }
    var seed: URL { root.appending(path: "seed.iso") }
    var baseDisk: URL { root.appending(path: "base.img") }
    var baseVariables: URL { root.appending(path: "base-nvram.bin") }
    var usbDiskImage: URL { root.appending(path: "usb-disk.img") }
    func folder(_ variant: String) -> URL { root.appending(path: variant, directoryHint: .isDirectory) }
}

func configuration(
    _ work: Work, variant: String, width: Int, height: Int, disk: URL, variables: URL, console: FileHandle,
    seed: URL? = nil, extraDisk: URL? = nil
) throws -> VZVirtualMachineConfiguration {
    let devices = try Devices(variant)
    let c = VZVirtualMachineConfiguration()
    c.label = "vzrd-\(variant)"
    c.cpuCount = 2
    c.memorySize = 2 << 30
    let platform = VZGenericPlatformConfiguration()
    guard let identifier = VZGenericMachineIdentifier(dataRepresentation: try Data(contentsOf: work.identifier)) else {
        throw ProbeError("machine identifier unreadable")
    }
    platform.machineIdentifier = identifier
    c.platform = platform
    let boot = VZEFIBootLoader()
    boot.variableStore = VZEFIVariableStore(url: variables)
    c.bootLoader = boot
    c.storageDevices = [
        VZVirtioBlockDeviceConfiguration(
            attachment: try VZDiskImageStorageDeviceAttachment(
                url: disk, readOnly: false, cachingMode: .cached, synchronizationMode: .full)),
        VZVirtioBlockDeviceConfiguration(
            attachment: try VZDiskImageStorageDeviceAttachment(
                url: seed ?? work.seed, readOnly: true, cachingMode: .cached, synchronizationMode: .full)),
    ]
    if let extraDisk {
        c.storageDevices.append(
            VZVirtioBlockDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(
                    url: extraDisk, readOnly: true, cachingMode: .cached, synchronizationMode: .full)))
    }
    if devices.usbDisk {
        if !FileManager.default.fileExists(atPath: work.usbDiskImage.path) {
            FileManager.default.createFile(atPath: work.usbDiskImage.path, contents: nil)
            try FileHandle(forWritingTo: work.usbDiskImage).truncate(atOffset: 16 << 20)
        }
        c.storageDevices.append(
            VZUSBMassStorageDeviceConfiguration(
                attachment: try VZDiskImageStorageDeviceAttachment(
                    url: work.usbDiskImage, readOnly: false, cachingMode: .cached, synchronizationMode: .full)))
    }
    let network = VZVirtioNetworkDeviceConfiguration()
    let macText = try String(contentsOf: work.mac, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let mac = VZMACAddress(string: macText) else { throw ProbeError("bad MAC \(macText)") }
    network.macAddress = mac
    network.attachment = VZNATNetworkDeviceAttachment()
    c.networkDevices = [network]
    c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    if devices.gpu {
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: width, heightInPixels: height)]
        c.graphicsDevices = [graphics]
    }
    var keyboards: [VZKeyboardConfiguration] = []
    var pointers: [VZPointingDeviceConfiguration] = []
    if devices.usbKeyboard { keyboards.append(VZUSBKeyboardConfiguration()) }
    if devices.usbPointer { pointers.append(VZUSBScreenCoordinatePointingDeviceConfiguration()) }
    if devices.macInput {
        keyboards.append(VZMacKeyboardConfiguration())
        pointers.append(VZMacTrackpadConfiguration())
    }
    c.keyboards = keyboards
    c.pointingDevices = pointers
    if devices.xhci { c.usbControllers = [VZXHCIControllerConfiguration()] }
    if devices.virtioInput { c.customVirtioDevices = [VirtioInputProbe.shared.configuration()] }
    let shares = VZVirtioFileSystemDeviceConfiguration(tag: "osmates")
    shares.share = VZMultipleDirectoryShare()
    c.directorySharingDevices = [shares]
    if devices.rosetta {
        let rosetta = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
        rosetta.share = try VZLinuxRosettaDirectoryShare()
        c.directorySharingDevices.append(rosetta)
    }
    c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    let port = VZVirtioConsoleDeviceSerialPortConfiguration()
    port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: console)
    c.serialPorts = [port]
    return c
}

// A virtio-input device (VIRTIO 1.3, 5.8) as far as VZCustomVirtioDevice allows: the driver writes `select` and
// `subsel` and reads `size` and the union, and the API calls nothing on those writes, so every question gets the same
// bytes. The union holds a name; the guest's evdev then shows what it made of it.
final class VirtioInputProbe: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate,
    @unchecked Sendable
{
    static let shared = VirtioInputProbe()
    let queue = DispatchQueue(label: "vzrd.virtio-input")
    var devices: [VZCustomVirtioDevice] = []

    func configuration() -> VZCustomVirtioDeviceConfiguration {
        let c = VZCustomVirtioDeviceConfiguration()
        c.deviceID = 18
        c.pciClassID = 0x09
        c.pciSubclassID = 0x80
        c.virtioQueueCount = 2
        var bytes = [UInt8](repeating: 0, count: 136)
        let name = Array("vzrd-input".utf8)
        bytes[2] = UInt8(name.count)
        bytes.replaceSubrange(8..<(8 + name.count), with: name)
        c.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: Data(bytes))
        c.supportsSaveRestore = true
        c.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: queue, delegate: self)
        return c
    }

    func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration, didCreateDevice device: VZCustomVirtioDevice
    ) {
        device.delegate = self
        devices.append(device)
        say("virtio-input: device created")
    }

    func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        say("virtio-input: DRIVER_OK, negotiated \(device.negotiatedFeatures.map { String(describing: $0) } ?? "none")")
    }

    func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        say("virtio-input: notification on a queue")
    }

    func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) { say("virtio-input: reset") }
    func customVirtioDeviceWillPause(_ device: VZCustomVirtioDevice) { say("virtio-input: pause") }
    func customVirtioDeviceWillResume(_ device: VZCustomVirtioDevice) { say("virtio-input: resume") }
    func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) { say("virtio-input: stop") }

    func customVirtioDeviceSaveState(forRestore device: VZCustomVirtioDevice) -> Data? {
        say("virtio-input: save state asked")
        return Data("vzrd-input-state".utf8)
    }

    func customVirtioDeviceShouldRestore(_ device: VZCustomVirtioDevice, saveState: Data) -> Bool {
        say("virtio-input: restore with \(String(decoding: saveState, as: UTF8.self))")
        return true
    }
}

struct Beat: CustomStringConvertible {
    var n: Int
    var up: Double
    var marker: String
    var boot: String
    var fb: String
    var modes: String
    var mode = ""
    var usb = ""
    var inputs = ""
    var ev = ""
    var description: String {
        "n=\(n) up=\(up) marker=\(marker) boot=\(boot.prefix(8)) fb=\(fb) modes=\(modes) mode=\(mode) usb=\(usb) inputs=\(inputs) ev=\(ev)"
    }
}

func consoleText(_ log: URL, from offset: Int) -> String {
    guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
    defer { try? handle.close() }
    try? handle.seek(toOffset: UInt64(offset))
    let data = (try? handle.readToEnd()) ?? Data()
    return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
}

func beats(_ log: URL, from offset: Int) -> [Beat] {
    consoleText(log, from: offset).components(separatedBy: "\n").compactMap { line in
        guard let start = line.range(of: "PROBE-HB ") else { return nil }
        var fields: [String: String] = [:]
        for part in line[start.upperBound...].split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            fields[String(pair[0])] = pair.count > 1 ? String(pair[1]) : ""
        }
        guard let n = fields["n"].flatMap(Int.init), let up = fields["up"].flatMap(Double.init),
            let marker = fields["marker"], let boot = fields["boot"]
        else { return nil }
        return Beat(
            n: n, up: up, marker: marker, boot: boot, fb: fields["fb"] ?? "", modes: fields["modes"] ?? "",
            mode: fields["mode"] ?? "", usb: fields["usb"] ?? "", inputs: fields["inputs"] ?? "", ev: fields["ev"] ?? "")
    }
}

@MainActor final class Probe: NSObject, VZVirtualMachineDelegate, VZGraphicsDisplayObserver {
    var guestStopped = false
    var views: [VZVirtualMachineView] = []
    var windows: [NSWindow] = []

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        say("delegate: guest stopped")
        DispatchQueue.main.async { MainActor.assumeIsolated { self.guestStopped = true } }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        say("delegate: stopped with error \(describe(error))")
    }

    nonisolated func displayDidBeginReconfiguration(_ display: VZGraphicsDisplay) {
        say("observer: display began reconfiguration at \(display.sizeInPixels)")
    }

    nonisolated func displayDidEndReconfiguration(_ display: VZGraphicsDisplay) {
        say("observer: display ended reconfiguration at \(display.sizeInPixels)")
    }

    // As the worker does: a view on the machine without a window, which never resizes the display by itself.
    func machine(_ configuration: VZVirtualMachineConfiguration) -> VZVirtualMachine {
        let vm = VZVirtualMachine(configuration: configuration)
        vm.delegate = self
        if !configuration.graphicsDevices.isEmpty {
            let view = VZVirtualMachineView()
            view.virtualMachine = vm
            view.automaticallyReconfiguresDisplay = false
            views.append(view)
            // Hold 2: a window that is never shown, as the worker's window with the machine's window closed, so that
            // AppKit events have a window number and coordinates (ADR-0011).
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            windows.append(window)
        }
        vm.graphicsDevices.first?.displays.first?.addObserver(self)
        return vm
    }

    // Keys and pointer moves to the view, as InputSynthesizer sends them, then the guest's evdev byte counts before
    // and 3 s after. 24 bytes are one input_event on arm64.
    func poke(_ log: URL, from offset: Int, label: String) async {
        guard let view = views.last, let window = view.window else { return }
        let before = beats(log, from: offset).last?.ev ?? "none"
        for (code, text) in [(UInt16(0), "a"), (UInt16(1), "s")] {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: text,
                        charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
                else { continue }
                if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        for point in [NSPoint(x: 100, y: 100), NSPoint(x: 400, y: 300), NSPoint(x: 900, y: 600)] {
            guard
                let event = NSEvent.mouseEvent(
                    with: .mouseMoved, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 0, pressure: 0)
            else { continue }
            view.mouseMoved(with: event)
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .seconds(3))
        let after = beats(log, from: offset).last?.ev ?? "none"
        say("INPUT [\(label)] evdev bytes before \(before), 3 s after two keystrokes and three moves \(after)")
    }

    func waitForBeat(_ log: URL, from offset: Int, timeout: Double, _ condition: (Beat) -> Bool) async -> Beat? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let beat = beats(log, from: offset).last, condition(beat) { return beat }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    func printInfo(_ log: URL, from offset: Int) {
        let lines = consoleText(log, from: offset).components(separatedBy: "\n")
        for line in lines where line.contains("PROBE-INFO") || line.contains("PROBE-PREPARED") {
            say("guest: " + line.trimmingCharacters(in: .whitespaces))
        }
    }

    func validateAll() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vzrd-validate-\(getpid())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let work = Work(root: folder)
        try VZGenericMachineIdentifier().dataRepresentation.write(to: work.identifier)
        try VZMACAddress.randomLocallyAdministered().string.write(to: work.mac, atomically: true, encoding: .utf8)
        for file in [work.seed, work.baseDisk] {
            FileManager.default.createFile(atPath: file.path, contents: nil)
            try FileHandle(forWritingTo: file).truncate(atOffset: 1 << 20)
        }
        _ = try VZEFIVariableStore(creatingVariableStoreAt: work.baseVariables)
        let console = try FileHandle(forWritingTo: work.seed)
        for variant in allVariants {
            let c = try configuration(
                work, variant: variant, width: 1280, height: 800, disk: work.baseDisk, variables: work.baseVariables,
                console: console)
            var line = "VALIDATE \(variant): "
            do { try c.validate(); line += "valid" } catch { line += "INVALID \(describe(error))" }
            do { try c.validateSaveRestoreSupport(); line += "; save/restore supported" } catch {
                line += "; save/restore NOT SUPPORTED \(describe(error))"
            }
            say(line)
        }
    }

    func prepare(_ work: Work, image: URL, kernelArguments: String) async throws {
        try? FileManager.default.removeItem(at: work.root)
        try FileManager.default.createDirectory(at: work.root, withIntermediateDirectories: true)
        try clone(image, to: work.baseDisk)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: work.baseDisk.path)
        try VZGenericMachineIdentifier().dataRepresentation.write(to: work.identifier)
        try VZMACAddress.randomLocallyAdministered().string.write(to: work.mac, atomically: true, encoding: .utf8)
        _ = try VZEFIVariableStore(creatingVariableStoreAt: work.baseVariables)
        let seedFolder = work.root.appending(path: "seed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: seedFolder, withIntermediateDirectories: true)
        try Data("instance-id: \"vzrd-probe-1\"\nlocal-hostname: \"vzrd\"\n".utf8).write(
            to: seedFolder.appending(path: "meta-data"))
        try Data(userData(kernelArguments: kernelArguments).utf8).write(to: seedFolder.appending(path: "user-data"))
        let hdiutil = Process()
        hdiutil.executableURL = URL(filePath: "/usr/bin/hdiutil")
        hdiutil.arguments = [
            "makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", work.seed.path,
            seedFolder.path,
        ]
        try hdiutil.run()
        hdiutil.waitUntilExit()
        guard hdiutil.terminationStatus == 0 else { throw ProbeError("hdiutil failed") }
        let log = work.root.appending(path: "prepare-console.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let console = try FileHandle(forWritingTo: log)
        let c = try configuration(
            work, variant: "none", width: 1280, height: 800, disk: work.baseDisk, variables: work.baseVariables,
            console: console)
        try c.validate()
        let vm = machine(c)
        try await vm.start()
        say("prepare: started the first boot; cloud-init powers the guest off when it is done")
        let deadline = Date().addingTimeInterval(420)
        while !guestStopped, Date() < deadline { try await Task.sleep(for: .seconds(1)) }
        printInfo(log, from: 0)
        guard guestStopped else {
            try? await vm.stop()
            throw ProbeError("the first boot did not power off in 420 s")
        }
        say("PREPARED base disk \(work.baseDisk.path)")
    }

    // Hold 3: boots the work's base disk with another disk attached read-only as vdc and a seed of a new instance whose
    // script prints what debugfs reads on that disk without replaying its journal, as GRUB reads it, then powers off.
    func inspect(_ work: Work, target: URL, tag: String) async throws {
        let folder = work.folder("inspect-\(tag)")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appending(path: "disk.img"), variables = folder.appending(path: "nvram.bin")
        let copy = folder.appending(path: "target.img"), seed = folder.appending(path: "seed.iso")
        try clone(work.baseDisk, to: disk)
        try clone(work.baseVariables, to: variables)
        try clone(target, to: copy)
        let seedFolder = folder.appending(path: "seed", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: seedFolder, withIntermediateDirectories: true)
        try Data("instance-id: \"vzrd-inspect-\(UUID().uuidString)\"\nlocal-hostname: \"vzrd\"\n".utf8).write(
            to: seedFolder.appending(path: "meta-data"))
        try Data(inspectUserData.utf8).write(to: seedFolder.appending(path: "user-data"))
        let hdiutil = Process()
        hdiutil.executableURL = URL(filePath: "/usr/bin/hdiutil")
        hdiutil.arguments = [
            "makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", seed.path,
            seedFolder.path,
        ]
        try hdiutil.run()
        hdiutil.waitUntilExit()
        guard hdiutil.terminationStatus == 0 else { throw ProbeError("hdiutil failed") }
        let log = folder.appending(path: "console.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let console = try FileHandle(forWritingTo: log)
        let c = try configuration(
            work, variant: "none", width: 1280, height: 800, disk: disk, variables: variables, console: console,
            seed: seed, extraDisk: copy)
        try c.validate()
        let vm = machine(c)
        try await vm.start()
        say("inspect: started a helper with \(target.path) read-only as vdc")
        let deadline = Date().addingTimeInterval(300)
        while !guestStopped, Date() < deadline { try await Task.sleep(for: .seconds(1)) }
        var inside = false
        for line in consoleText(log, from: 0).components(separatedBy: "\n") {
            if line.contains("INSPECT-BEGIN") { inside = true }
            if inside { say("inspect: " + line) }
            if line.contains("INSPECT-END") { inside = false }
        }
        if !guestStopped {
            say("inspect: the helper did not power off in 300 s")
            try? await vm.stop()
        }
    }

    // Start, resize if asked, pause, save, keep the disk as a snapshot does, then restore in this process into a new
    // VZVirtualMachine of the same configuration object.
    func save(_ work: Work, variant: String, resize: (Int, Int)?) async throws {
        let folder = work.folder(resize.map { "\(variant)-r\($0.0)x\($0.1)" } ?? variant)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let disk = folder.appending(path: "disk.img"), variables = folder.appending(path: "nvram.bin")
        try clone(work.baseDisk, to: disk)
        try clone(work.baseVariables, to: variables)
        let log = folder.appending(path: "console.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let console = try FileHandle(forWritingTo: log)
        let c = try configuration(
            work, variant: variant, width: 1280, height: 800, disk: disk, variables: variables, console: console)
        do { try c.validate(); say("VALIDATE \(variant): valid") } catch {
            say("VALIDATE \(variant): INVALID \(describe(error))")
            return
        }
        do { try c.validateSaveRestoreSupport(); say("SAVE-RESTORE-SUPPORT \(variant): supported") } catch {
            say("SAVE-RESTORE-SUPPORT \(variant): NOT SUPPORTED \(describe(error))")
        }
        var vm = machine(c)
        try await vm.start()
        say("started (cold boot)")
        guard let first = await waitForBeat(log, from: 0, timeout: 240, { $0.n >= 3 }) else {
            say("NO-HEARTBEAT in 240 s")
            try? await vm.stop()
            return
        }
        printInfo(log, from: 0)
        say("heartbeat: \(first)")
        await poke(log, from: 0, label: "before the save")
        let display = vm.graphicsDevices.first?.displays.first
        if let display { say("display \(display.sizeInPixels)") }
        if let (width, height) = resize, let display {
            let target = CGSize(width: width, height: height)
            do {
                try display.reconfigure(sizeInPixels: target)
                say("reconfigure to \(width)x\(height) accepted")
            } catch { say("reconfigure FAILED \(describe(error))") }
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline, display.sizeInPixels != target { try await Task.sleep(for: .milliseconds(200)) }
            say("display after reconfigure \(display.sizeInPixels)")
            try await Task.sleep(for: .seconds(4))
            say("heartbeat after reconfigure: \(beats(log, from: 0).last.map(\.description) ?? "none")")
        }
        try await vm.pause()
        let atSave = beats(log, from: 0).last
        say("paused; last heartbeat \(atSave.map(\.description) ?? "none")")
        let state = folder.appending(path: "state.vzvmsave")
        var clock = Date()
        do {
            try await vm.saveMachineStateTo(url: state)
            say(String(format: "SAVE ok in %.2f s, %d MiB", Date().timeIntervalSince(clock), fileSize(state) >> 20))
        } catch {
            say("SAVE FAILED \(describe(error))")
        }
        if let display { say("display at save \(display.sizeInPixels)") }
        try fullSync(disk)
        try clone(disk, to: folder.appending(path: "snap-disk.img"))
        try clone(variables, to: folder.appending(path: "snap-nvram.bin"))
        if let atSave {
            try Data("\(atSave.marker) \(atSave.boot) \(atSave.up)\n".utf8).write(to: folder.appending(path: "saved-beat.txt"))
        }
        try await vm.stop()
        say("stopped")
        guard fileSize(state) > 0 else { return }
        try clone(folder.appending(path: "snap-disk.img"), to: disk)
        try clone(folder.appending(path: "snap-nvram.bin"), to: variables)
        vm = machine(c)
        clock = Date()
        _ = clock
        _ = await restoreAndCheck(vm, label: "same process, same configuration object", state: state, log: log, saved: atSave)
    }

    func restoreAndCheck(_ vm: VZVirtualMachine, label: String, state: URL, log: URL, saved: Beat?) async -> Bool {
        let offset = fileSize(log)
        let clock = Date()
        do {
            try await vm.restoreMachineStateFrom(url: state)
        } catch {
            say("RESTORE FAILED [\(label)] \(describe(error)); machine state \(vm.state.rawValue)")
            return false
        }
        say(String(format: "RESTORE ok [\(label)] in %.2f s; machine state %d", Date().timeIntervalSince(clock), vm.state.rawValue))
        if let display = vm.graphicsDevices.first?.displays.first { say("display after restore \(display.sizeInPixels)") }
        do { try await vm.resume() } catch {
            say("RESUME FAILED [\(label)] \(describe(error))")
            return false
        }
        guard let beat = await waitForBeat(log, from: offset, timeout: 30, { _ in true }) else {
            say("NO-HEARTBEAT within 30 s of the resume [\(label)]")
            try? await vm.stop()
            return false
        }
        let continued = saved.map { beat.marker == $0.marker && beat.boot == $0.boot && beat.up >= $0.up } ?? false
        say("\(continued ? "RESTORED" : "NOT-CONTINUED") [\(label)] first heartbeat after the resume: \(beat); at save: \(saved.map(\.description) ?? "none")")
        await poke(log, from: offset, label: "after the restore, \(label)")
        try? await Task.sleep(for: .seconds(3))
        say("last heartbeat: \(beats(log, from: offset).last.map(\.description) ?? "none")")
        try? await vm.stop()
        return continued
    }

    func savedBeat(_ folder: URL) -> Beat? {
        guard let text = try? String(contentsOf: folder.appending(path: "saved-beat.txt"), encoding: .utf8) else { return nil }
        let parts = text.split(separator: " ").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 3, let up = Double(parts[2]) else { return nil }
        return Beat(n: 0, up: up, marker: parts[0], boot: parts[1], fb: "", modes: "")
    }

    // A new process and a configuration built anew, as a new worker builds it.
    func restore(
        _ work: Work, variant: String, width: Int, height: Int, thenStart: Bool, devices: String?, dir: String?
    ) async throws {
        let folder = work.folder(dir ?? variant)
        let disk = folder.appending(path: "disk.img"), variables = folder.appending(path: "nvram.bin")
        try clone(folder.appending(path: "snap-disk.img"), to: disk)
        try clone(folder.appending(path: "snap-nvram.bin"), to: variables)
        let log = folder.appending(path: "console.log")
        let console = try FileHandle(forWritingTo: log)
        try console.seekToEnd()
        let c = try configuration(
            work, variant: devices ?? variant, width: width, height: height, disk: disk, variables: variables,
            console: console)
        try c.validate()
        let vm = machine(c)
        let label = "new process, new configuration of \(devices ?? variant), scanout \(width)x\(height)"
        let restored = await restoreAndCheck(
            vm, label: label, state: folder.appending(path: "state.vzvmsave"), log: log, saved: savedBeat(folder))
        guard !restored, thenStart else { return }
        say("machine state after the refused restore \(vm.state.rawValue); starting the same VZVirtualMachine")
        let offset = fileSize(log)
        try await vm.start()
        if let beat = await waitForBeat(log, from: offset, timeout: 180, { _ in true }) {
            say("COLD START of the same object booted: \(beat)")
        } else {
            say("COLD START of the same object: no heartbeat in 180 s")
        }
        try? await vm.stop()
    }

    // The fallback osmatesd takes: the snapshot's disk started cold in a new process.
    func cold(_ work: Work, variant: String, seconds: Double, dir: String?) async throws {
        let folder = work.folder(dir ?? variant)
        let disk = folder.appending(path: "disk.img"), variables = folder.appending(path: "nvram.bin")
        try clone(folder.appending(path: "snap-disk.img"), to: disk)
        try clone(folder.appending(path: "snap-nvram.bin"), to: variables)
        let log = folder.appending(path: "console.log")
        let console = try FileHandle(forWritingTo: log)
        try console.seekToEnd()
        let offset = fileSize(log)
        let c = try configuration(
            work, variant: variant, width: 1280, height: 800, disk: disk, variables: variables, console: console)
        try c.validate()
        let vm = machine(c)
        let clock = Date()
        try await vm.start()
        say("cold start of the snapshot disk")
        let beat = await waitForBeat(log, from: offset, timeout: seconds, { _ in true })
        let text = consoleText(log, from: offset).components(separatedBy: "\n")
        for line in text where line.contains("Linux version") || line.contains("EXT4-fs") || line.contains("Reached target")
            || line.contains("Failed") || line.contains("login:") || line.contains("PROBE-INFO") || line.contains("fsck")
            || line.contains("drm") || line.contains("virtio_gpu") || line.contains("usb ") || line.contains("input:")
        {
            say("console: \(line.trimmingCharacters(in: .whitespaces))")
        }
        if let beat {
            say(String(format: "COLD START booted: first heartbeat %.1f s after start: \(beat)", Date().timeIntervalSince(clock)))
        } else {
            say("COLD START: no heartbeat in \(seconds) s; last console lines:")
            for line in text.suffix(40) { say("console: \(line)") }
        }
        try? await vm.stop()
    }
}

func userData(kernelArguments: String) -> String { #"""
#cloud-config
write_files:
  - path: /usr/local/sbin/probe-heartbeat
    permissions: "0755"
    content: |
      #!/bin/sh
      out=/dev/hvc0
      [ -s /dev/shm/probe-marker ] || od -An -N8 -tx1 /dev/urandom | tr -d ' \n' > /dev/shm/probe-marker
      boot=$(cat /proc/sys/kernel/random/boot_id)
      config=/boot/config-$(uname -r)
      udevadm settle -t 15 2>/dev/null
      for dev in /dev/input/event*; do
        [ -e "$dev" ] || continue
        cat "$dev" > /dev/shm/ev-${dev##*/} &
      done
      {
        echo "PROBE-INFO kernel $(uname -r)"
        echo "PROBE-INFO cmdline $(cat /proc/cmdline)"
        for option in DRM DRM_VIRTIO_GPU DRM_SIMPLEDRM FB_EFI SYSFB_SIMPLEFB FRAMEBUFFER_CONSOLE USB_SUPPORT USB USB_XHCI_HCD USB_XHCI_PCI USB_HID HID_GENERIC VIRTIO_INPUT; do
          echo "PROBE-INFO config $(grep -E "^CONFIG_$option=|^# CONFIG_$option is not set" "$config" | head -1)"
        done
        echo "PROBE-INFO drm $(ls /sys/class/drm 2>/dev/null | tr '\n' ' ')"
        echo "PROBE-INFO graphics $(ls /sys/class/graphics 2>/dev/null | tr '\n' ' ')"
        echo "PROBE-INFO input $(grep -h '^N:' /proc/bus/input/devices 2>/dev/null | tr '\n' ' ')"
        echo "PROBE-INFO inputbits $(grep -h -E '^(N|B):' /proc/bus/input/devices 2>/dev/null | tr '\n' '|')"
        echo "PROBE-INFO virtio $(for d in /sys/bus/virtio/devices/*; do printf '%s=%s:%s ' "$(basename $d)" "$(cat $d/device)" "$(basename $(readlink $d/driver) 2>/dev/null)"; done)"
        echo "PROBE-INFO usb $(ls /sys/bus/usb/devices 2>/dev/null | tr '\n' ' ')"
        echo "PROBE-INFO pci $(for d in /sys/bus/pci/devices/*; do printf '%s=%s:%s ' "$(basename $d)" "$(cat $d/vendor)" "$(cat $d/device)"; done)"
        echo "PROBE-INFO modules $(cut -d' ' -f1 /proc/modules | tr '\n' ' ')"
        echo "PROBE-INFO consoles $(cat /sys/class/tty/console/active 2>/dev/null)"
      } > $out
      n=0
      while :; do
        n=$((n+1))
        mode=$(grep -h -o 'mode: "[0-9x]*"' /sys/kernel/debug/dri/*/state 2>/dev/null | head -1 | tr -dc '0-9x')
        usb=$(ls /sys/bus/usb/devices 2>/dev/null | wc -l | tr -d ' ')
        inputs=$(ls /dev/input 2>/dev/null | grep -c event)
        ev=$(for f in /dev/shm/ev-event*; do [ -e "$f" ] && printf '%s:%s,' "${f##*/ev-}" "$(stat -c %s "$f")"; done)
        printf 'PROBE-HB n=%s up=%s marker=%s boot=%s fb=%s modes=%s mode=%s usb=%s inputs=%s ev=%s\n' "$n" "$(cut -d' ' -f1 /proc/uptime)" "$(cat /dev/shm/probe-marker)" "$boot" "$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null)" "$(cat /sys/class/drm/card*-Virtual-1/modes 2>/dev/null | head -1)" "$mode" "$usb" "$inputs" "$ev" > $out
        sleep 1
      done
  - path: /etc/systemd/system/probe-heartbeat.service
    content: |
      [Unit]
      Description=vz-restore-display probe heartbeat

      [Service]
      ExecStart=/usr/local/sbin/probe-heartbeat
      Restart=always
      RestartSec=1

      [Install]
      WantedBy=multi-user.target
  - path: /etc/default/grub.d/90-osmates-console.cfg
    content: |
      GRUB_CMDLINE_LINUX="$(printf %s "${GRUB_CMDLINE_LINUX-}" | sed -E 's/(^| )console=[^ ]*//g')"
      GRUB_CMDLINE_LINUX_DEFAULT="$(printf %s "${GRUB_CMDLINE_LINUX_DEFAULT-}" | sed -E 's/(^| )console=[^ ]*//g')"
      GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT console=hvc0 console=tty0 \#(kernelArguments)"
runcmd:
  - [systemctl, daemon-reload]
  - [systemctl, enable, probe-heartbeat.service]
  - [update-grub]
  - [systemctl, start, --no-block, probe-heartbeat.service]
  - [sh, -c, "sleep 3; echo PROBE-PREPARED > /dev/hvc0"]
power_state:
  mode: poweroff
  delay: now
  condition: true
"""# }

let inspectUserData = #"""
#cloud-config
write_files:
  - path: /usr/local/sbin/vzrd-inspect
    permissions: "0755"
    content: |
      #!/bin/sh
      d=/dev/vdc
      {
        echo INSPECT-BEGIN
        lsblk -o NAME,SIZE,FSTYPE,PARTUUID,UUID $d
        dumpe2fs -h ${d}1 2>/dev/null | grep -E "Filesystem state|Filesystem features|Block count|Last mount time|Last write time|Journal sequence"
        debugfs -R "stat /boot/grub/grub.cfg" ${d}1 2>&1 | head -14
        debugfs -R "ls -l /boot/grub" ${d}1 2>&1 | grep -v "^$" | head -30
        echo "grub.cfg bytes as GRUB reads them: $(debugfs -R 'cat /boot/grub/grub.cfg' ${d}1 2>/dev/null | wc -c)"
        debugfs -R "cat /boot/grub/grub.cfg" ${d}1 2>/dev/null | grep -a -n -E "^menuentry|^[[:space:]]+linux[[:space:]]|search" | head -10
        echo "console cfg: $(debugfs -R 'cat /etc/default/grub.d/90-osmates-console.cfg' ${d}1 2>/dev/null | wc -c) bytes"
        echo "journal: $(debugfs -R 'logdump' ${d}1 2>/dev/null | grep -E 'Found expected sequence|No magic number|transaction' | tail -4 | tr '\n' ' ')"
        mkdir -p /mnt/esp
        if mount -o ro ${d}15 /mnt/esp; then
          for f in $(find /mnt/esp -name grub.cfg); do echo "esp $f:"; cat "$f"; done
          umount /mnt/esp
        fi
        echo INSPECT-END
      } > /dev/hvc0 2>&1
runcmd:
  - [/usr/local/sbin/vzrd-inspect]
power_state:
  mode: poweroff
  delay: now
  condition: true
"""#

let arguments = CommandLine.arguments
func size(_ text: String) -> (Int, Int)? {
    let parts = text.split(separator: "x").compactMap { Int($0) }
    return parts.count == 2 ? (parts[0], parts[1]) : nil
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    let probe = Probe()
    do {
        switch arguments.count > 1 ? arguments[1] : "" {
        case "validate":
            try probe.validateAll()
        case "prepare" where arguments.count >= 4:
            try await probe.prepare(
                Work(root: URL(filePath: arguments[2])), image: URL(filePath: arguments[3]),
                kernelArguments: arguments.count > 4 ? arguments[4] : "")
        case "save" where arguments.count >= 4:
            try await probe.save(
                Work(root: URL(filePath: arguments[2])), variant: arguments[3],
                resize: arguments.count > 4 ? size(arguments[4]) : nil)
        case "restore" where arguments.count >= 5:
            guard let (width, height) = size(arguments[4]) else { throw ProbeError("size WxH") }
            try await probe.restore(
                Work(root: URL(filePath: arguments[2])), variant: arguments[3], width: width, height: height,
                thenStart: arguments.dropFirst(5).contains("start"),
                devices: arguments.dropFirst(5).first { $0.hasPrefix("as=") }.map { String($0.dropFirst(3)) },
                dir: arguments.dropFirst(5).first { $0.hasPrefix("dir=") }.map { String($0.dropFirst(4)) })
        case "inspect" where arguments.count == 5:
            try await probe.inspect(
                Work(root: URL(filePath: arguments[2])), target: URL(filePath: arguments[3]), tag: arguments[4])
        case "cold" where arguments.count >= 5:
            try await probe.cold(
                Work(root: URL(filePath: arguments[2])), variant: arguments[3], seconds: Double(arguments[4]) ?? 180,
                dir: arguments.dropFirst(5).first { $0.hasPrefix("dir=") }.map { String($0.dropFirst(4)) })
        default:
            print("usage: probe validate | prepare <work> <image> | save <work> <variant> [WxH] | restore <work> <variant> <WxH> [start] [as=v] [dir=d] | cold <work> <variant> <seconds> [dir=d]")
            exit(64)
        }
    } catch {
        say("FAILED: \(describe(error))")
        exit(2)
    }
    exit(0)
}
app.run()

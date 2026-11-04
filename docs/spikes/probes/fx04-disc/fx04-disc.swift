// FX-04 probe V1: a library machine's bundle on Virtualization.framework with an explicit xHCI controller, a USB mass
// storage disc attached and detached while it runs, and saved memory restored with the disc there, gone or other.
// Evidence, not product code (ADR-0152).
//
// fx04-disc config <bundle> [display] [disc=<iso>:<uuid>]        validate() and validateSaveRestoreSupport()
// fx04-disc run <bundle> <work> [display] [noxhci] [disc=<iso>:<uuid>] [restore=<file>] [reattach=<iso>:<uuid>]
//                                                                 boots, or restores and resumes, then runs <work>/cmd
//
// <work>/cmd lines are `<n> <verb> <arguments>`, answered with DONE <n> or FAIL <n>: connect [s], sh and bg
// (<id> root <timeout s> <script file>), reap <id>, attach <iso> <uuid>, detach <uuid>, list, save <file>, stop [s],
// state, quit. A disc is always a clone of the named ISO in <work>/discs, as the worker hands the framework one.
import Darwin
import Foundation
import Virtualization

setvbuf(stdout, nil, _IONBF, 0)

let wallFormat: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter
}()
func say(_ text: String) { print("[\(wallFormat.string(from: Date()))] \(text)") }
func fail(_ text: String) -> Never {
    say("failed: \(text)")
    exit(1)
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - The bundle

struct Machine {
    let root: URL
    let system: String
    let cpuCount: Int
    let memorySize: UInt64
    let width: Int
    let height: Int
    let pixelsPerInch: Int
    let macAddress: String

    init(_ root: URL) throws {
        self.root = root
        let data = try Data(contentsOf: root.appending(path: "config.json"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProbeError("config.json is no object")
        }
        system = json["operatingSystem"] as? String ?? "linux"
        cpuCount = json["cpuCount"] as? Int ?? 2
        memorySize = (json["memorySize"] as? NSNumber)?.uint64Value ?? 2 << 30
        let display = json["display"] as? [String: Any] ?? [:]
        width = display["width"] as? Int ?? 1280
        height = display["height"] as? Int ?? 800
        let scale = display["scale"] as? Int ?? 1
        pixelsPerInch = display["pixelsPerInch"] as? Int ?? 80 * scale
        func find(_ key: String, in value: Any?) -> String? {
            if let object = value as? [String: Any] {
                if let found = object[key] as? String { return found }
                for child in object.values { if let found = find(key, in: child) { return found } }
            }
            return nil
        }
        guard let mac = find("macAddress", in: json["network"]) else { throw ProbeError("no MAC address") }
        macAddress = mac
    }
}

struct Options {
    var display = false
    var xhci = true
    var disc: (iso: URL, uuid: UUID)?
    var restore: URL?
    // A device attached between the restore and the resume, as a hot-plugged one at the save.
    var reattach: (iso: URL, uuid: UUID)?

    init(_ words: ArraySlice<String>) throws {
        for word in words {
            switch word {
            case "display": display = true
            case "noxhci": xhci = false
            case let w where w.hasPrefix("disc="):
                let parts = w.dropFirst(5).split(separator: ":").map(String.init)
                guard parts.count == 2, let uuid = UUID(uuidString: parts[1]) else { throw ProbeError("disc=<iso>:<uuid>") }
                disc = (URL(filePath: parts[0]), uuid)
            case let w where w.hasPrefix("restore="): restore = URL(filePath: String(w.dropFirst(8)))
            case let w where w.hasPrefix("reattach="):
                let parts = w.dropFirst(9).split(separator: ":").map(String.init)
                guard parts.count == 2, let uuid = UUID(uuidString: parts[1]) else {
                    throw ProbeError("reattach=<iso>:<uuid>")
                }
                reattach = (URL(filePath: parts[0]), uuid)
            default: throw ProbeError("unknown option \(word)")
            }
        }
    }
}

// As the worker does: a clone of the image, read-only, cached, synchronized in full (FX-20).
func discDevice(_ iso: URL, uuid: UUID, work: URL) throws -> VZUSBMassStorageDeviceConfiguration {
    let folder = work.appending(path: "discs", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let clone = folder.appending(path: "\(uuid.uuidString)-\(UUID().uuidString.prefix(8)).iso")
    guard copyfile(iso.path, clone.path, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0 else {
        throw ProbeError("clone of \(iso.path): \(String(cString: strerror(errno)))")
    }
    let attachment = try VZDiskImageStorageDeviceAttachment(
        url: clone, readOnly: true, cachingMode: .cached, synchronizationMode: .full)
    let device = VZUSBMassStorageDeviceConfiguration(attachment: attachment)
    device.uuid = uuid
    return device
}

// What VirtualMachineConfigurationBuilder gives a library Linux or macOS machine, with the options' xHCI controller.
func configuration(for machine: Machine, options: Options, work: URL, console: FileHandle?) throws
    -> VZVirtualMachineConfiguration
{
    let c = VZVirtualMachineConfiguration()
    c.cpuCount = machine.cpuCount
    c.memorySize = machine.memorySize
    c.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    let root = machine.root
    var disks = [
        VZVirtioBlockDeviceConfiguration(
            attachment: try VZDiskImageStorageDeviceAttachment(
                url: root.appending(path: "disk.img"), readOnly: false, cachingMode: .cached,
                synchronizationMode: .full))
    ]
    if machine.system == "macOS" {
        let platform = VZMacPlatformConfiguration()
        guard
            let model = VZMacHardwareModel(
                dataRepresentation: try Data(contentsOf: root.appending(path: "hardware-model.bin"))),
            model.isSupported
        else { throw ProbeError("hardware model") }
        platform.hardwareModel = model
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: root.appending(path: "auxiliary-storage.bin"))
        // As OSMates makes it at a clone's first start.
        let identifierFile = root.appending(path: "machine-identifier.bin")
        if !FileManager.default.fileExists(atPath: identifierFile.path) {
            try VZMacMachineIdentifier().dataRepresentation.write(to: identifierFile, options: .atomic)
        }
        guard let identifier = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: identifierFile)) else {
            throw ProbeError("machine identifier")
        }
        platform.machineIdentifier = identifier
        c.platform = platform
        c.bootLoader = VZMacOSBootLoader()
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(
                widthInPixels: machine.width, heightInPixels: machine.height, pixelsPerInch: machine.pixelsPerInch)
        ]
        c.graphicsDevices = [graphics]
        c.keyboards = [VZMacKeyboardConfiguration()]
        c.pointingDevices = [VZMacTrackpadConfiguration()]
    } else {
        let platform = VZGenericPlatformConfiguration()
        guard
            let identifier = VZGenericMachineIdentifier(
                dataRepresentation: try Data(contentsOf: root.appending(path: "machine-identifier.bin")))
        else { throw ProbeError("machine identifier") }
        platform.machineIdentifier = identifier
        c.platform = platform
        let boot = VZEFIBootLoader()
        boot.variableStore = VZEFIVariableStore(url: root.appending(path: "nvram.bin"))
        c.bootLoader = boot
        let seed = root.appending(path: "cidata.iso")
        if FileManager.default.fileExists(atPath: seed.path) {
            disks.append(
                VZVirtioBlockDeviceConfiguration(
                    attachment: try VZDiskImageStorageDeviceAttachment(
                        url: seed, readOnly: true, cachingMode: .cached, synchronizationMode: .full)))
        }
        if options.display {
            let graphics = VZVirtioGraphicsDeviceConfiguration()
            graphics.scanouts = [
                VZVirtioGraphicsScanoutConfiguration(widthInPixels: machine.width, heightInPixels: machine.height)
            ]
            c.graphicsDevices = [graphics]
            c.keyboards = [VZUSBKeyboardConfiguration()]
            c.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        }
        if let console {
            let port = VZVirtioConsoleDeviceSerialPortConfiguration()
            port.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: console)
            c.serialPorts = [port]
        }
    }
    c.storageDevices = disks
    let network = VZVirtioNetworkDeviceConfiguration()
    guard let mac = VZMACAddress(string: machine.macAddress) else { throw ProbeError("MAC address") }
    network.macAddress = mac
    network.attachment = VZNATNetworkDeviceAttachment()
    c.networkDevices = [network]
    let shares = VZVirtioFileSystemDeviceConfiguration(tag: "osmates")
    shares.share = VZMultipleDirectoryShare()
    c.directorySharingDevices = [shares]
    c.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    if options.xhci {
        let controller = VZXHCIControllerConfiguration()
        if let disc = options.disc {
            controller.usbDevices = [try discDevice(disc.iso, uuid: disc.uuid, work: work)]
        }
        c.usbControllers = [controller]
    }
    return c
}

// MARK: - The guest agent (ADR-0032 frames, JSON-RPC 2.0)

func hexID() -> String { String((0..<16).map { _ in "0123456789abcdef".randomElement()! }) }

final class Agent {
    let connection: VZVirtioSocketConnection
    let fd: Int32
    var nextID = 1
    var buffer = Data()

    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
        fd = connection.fileDescriptor
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw ProbeError("write: \(String(cString: strerror(errno)))")
                }
                sent += n
            }
        }
    }

    private func fill(_ count: Int, deadline: Date) throws {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while buffer.count < count {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw ProbeError("timed out") }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(left, 1) * 1000))
            if ready < 0 {
                if errno == EINTR { continue }
                throw ProbeError("poll: \(String(cString: strerror(errno)))")
            }
            if ready == 0 { continue }
            let n = read(fd, &chunk, chunk.count)
            if n == 0 { throw ProbeError("the agent closed the connection") }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw ProbeError("read: \(String(cString: strerror(errno)))")
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func readMessage(deadline: Date) throws -> (json: [String: Any], data: Data) {
        try fill(8, deadline: deadline)
        let header = [UInt8](buffer.prefix(8))
        let jsonLength = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        let dataLength = Int(header[4]) << 24 | Int(header[5]) << 16 | Int(header[6]) << 8 | Int(header[7])
        guard jsonLength <= 1 << 20, dataLength <= 1 << 20 else { throw ProbeError("frame too large") }
        try fill(8 + jsonLength + dataLength, deadline: deadline)
        let start = buffer.startIndex
        let json = buffer.subdata(in: start + 8..<start + 8 + jsonLength)
        let data = buffer.subdata(in: start + 8 + jsonLength..<start + 8 + jsonLength + dataLength)
        buffer = Data(buffer.dropFirst(8 + jsonLength + dataLength))
        guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw ProbeError("a message that is no object")
        }
        return (object, data)
    }

    func call(_ method: String, _ params: [String: Any], timeout: TimeInterval = 30) throws
        -> (result: [String: Any], data: Data)
    {
        let id = nextID
        nextID += 1
        let request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let json = try JSONSerialization.data(withJSONObject: request)
        var frame = Data()
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(json)
        try write(frame)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let message = try readMessage(deadline: deadline)
            guard (message.json["id"] as? Int) == id else { continue }
            if let error = message.json["error"] as? [String: Any] {
                throw ProbeError("\(method): \(error["code"] ?? "?") \(error["message"] ?? "")")
            }
            return (message.json["result"] as? [String: Any] ?? [:], message.data)
        }
    }

    func start(script: String, timeout: Int) throws -> String {
        let params: [String: Any] = ["id": hexID(), "argv": ["/bin/sh", "-c", script], "timeoutMs": timeout * 1000]
        guard let process = try call("process/start", params).result["process"] as? String else {
            throw ProbeError("no process")
        }
        return process
    }

    func finish(_ process: String, timeout: Int) throws -> (status: String, stdout: Data, stderr: Data) {
        var out = Data()
        var err = Data()
        var offsets = ["stdout": 0, "stderr": 0]
        var ended = ["stdout": false, "stderr": false]
        let deadline = Date().addingTimeInterval(TimeInterval(timeout + 30))
        while Date() < deadline {
            for stream in ["stdout", "stderr"] where !ended[stream]! {
                let output = try call(
                    "process/output",
                    ["process": process, "stream": stream, "offset": offsets[stream]!, "max": 512 * 1024, "waitMs": 500])
                if stream == "stdout" { out.append(output.data) } else { err.append(output.data) }
                offsets[stream]! += output.data.count
                if output.result["end"] as? Bool == true { ended[stream] = true }
            }
            let status = try call("process/wait", ["process": process, "waitMs": 500]).result
            if status["running"] as? Bool == false, ended["stdout"]!, ended["stderr"]! {
                _ = try? call("process/release", ["process": process])
                return (status.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ","), out, err)
            }
        }
        throw ProbeError("the process did not end in time")
    }
}

// MARK: - A run

final class Runner: NSObject, VZVirtualMachineDelegate {
    let machine: Machine
    let options: Options
    let work: URL
    var vm: VZVirtualMachine!
    var agent: Agent?
    var background: [String: (process: String, timeout: Int)] = [:]
    var stopped = false

    init(machine: Machine, options: Options, work: URL) {
        self.machine = machine
        self.options = options
        self.work = work
    }

    func onMain<T>(_ body: @escaping (@escaping (Result<T, any Error>) -> Void) -> Void) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<T, any Error>!
        DispatchQueue.main.async {
            body { result in
                outcome = result
                semaphore.signal()
            }
        }
        semaphore.wait()
        return try outcome.get()
    }

    func onMainVoid(_ body: @escaping (@escaping ((any Error)?) -> Void) -> Void) throws {
        let _: Bool = try onMain { done in body { error in done(error.map { .failure($0) } ?? .success(true)) } }
    }

    func boot() {
        do {
            FileManager.default.createFile(atPath: work.appending(path: "console.log").path, contents: nil)
            let console = try FileHandle(forWritingTo: work.appending(path: "console.log"))
            console.seekToEndOfFile()
            let configuration = try configuration(for: machine, options: options, work: work, console: console)
            try configuration.validate()
            do {
                try configuration.validateSaveRestoreSupport()
                say("save and restore supported")
            } catch {
                say("save and restore NOT supported: \(error)")
            }
            vm = VZVirtualMachine(configuration: configuration)
            vm.delegate = self
        } catch {
            fail("configuration: \(error)")
        }
        let begun = Date()
        if let restore = options.restore {
            vm.restoreMachineStateFrom(url: restore) { error in
                if let error {
                    say("RESTORE-FAILED after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s: \(error)")
                    exit(3)
                }
                say("restored in \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s")
                let resume = {
                    self.vm.resume { result in
                        switch result {
                        case .success: say("RESUMED after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s")
                        case .failure(let error):
                            say("RESUME-FAILED: \(error)")
                            exit(3)
                        }
                        self.serve()
                    }
                }
                guard let reattach = self.options.reattach else { return resume() }
                do {
                    let device = try VZUSBMassStorageDevice(
                        configuration: try discDevice(reattach.iso, uuid: reattach.uuid, work: self.work))
                    guard let controller = self.vm.usbControllers.first else { throw ProbeError("no controller") }
                    controller.attach(device: device) { error in
                        say(error.map { "REATTACH-FAILED before the resume: \($0)" } ?? "REATTACHED before the resume")
                        resume()
                    }
                } catch {
                    say("REATTACH-FAILED before the resume: \(error)")
                    resume()
                }
            }
        } else {
            vm.start { result in
                switch result {
                case .success: say("STARTED")
                case .failure(let error):
                    say("START-FAILED: \(error)")
                    exit(3)
                }
                self.serve()
            }
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        say("guest stopped")
        stopped = true
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        say("stopped with error \(error)")
        stopped = true
    }

    func connect(within seconds: TimeInterval) throws -> Agent {
        if let agent { return agent }
        let begun = Date()
        while -begun.timeIntervalSinceNow < seconds {
            let attempt: Result<VZVirtioSocketConnection, any Error> = Result {
                try onMain { done in
                    guard let device = self.vm.socketDevices.first as? VZVirtioSocketDevice else {
                        done(.failure(ProbeError("no socket device")))
                        return
                    }
                    device.connect(toPort: 1023) { done($0.mapError { $0 as any Error }) }
                }
            }
            if case .success(let connection) = attempt {
                let candidate = Agent(connection)
                if (try? candidate.call("hello", ["version": 2], timeout: 10)) != nil {
                    say("agent answered after \(String(format: "%.1f", -begun.timeIntervalSinceNow)) s")
                    agent = candidate
                    return candidate
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw ProbeError("no agent in \(Int(seconds)) s")
    }

    func serve() {
        Thread.detachNewThread { self.commandLoop() }
    }

    func commandLoop() {
        let file = work.appending(path: "cmd")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        try? FileManager.default.createDirectory(at: work.appending(path: "guest"), withIntermediateDirectories: true)
        var done = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count
        while true {
            let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
            while done < lines.count {
                let words = lines[done].split(separator: " ").map(String.init)
                done += 1
                guard let number = words.first, words.count >= 2 else { continue }
                do {
                    say("DONE \(number) \(words[1]) \(try execute(words[1], Array(words.dropFirst(2))))")
                } catch {
                    say("FAIL \(number) \(words[1]) \(error)")
                }
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    var controller: VZUSBController {
        get throws {
            try onMain { done in
                guard let controller = self.vm.usbControllers.first else {
                    done(.failure(ProbeError("no USB controller")))
                    return
                }
                done(.success(controller))
            }
        }
    }

    func execute(_ verb: String, _ arguments: [String]) throws -> String {
        let guest = work.appending(path: "guest")
        switch verb {
        case "connect":
            _ = try connect(within: TimeInterval(arguments.first.flatMap(Int.init) ?? 300))
            return "connected"
        case "sh", "bg":
            guard arguments.count == 4, let timeout = Int(arguments[2]) else { throw ProbeError("usage") }
            let script = try String(contentsOf: URL(filePath: arguments[3]), encoding: .utf8)
            let agent = try connect(within: 300)
            let begun = Date()
            let process = try agent.start(script: script, timeout: timeout)
            if verb == "bg" {
                background[arguments[0]] = (process, timeout)
                return "started \(process)"
            }
            return try collect(arguments[0], process, timeout: timeout, begun: begun, into: guest)
        case "reap":
            guard let id = arguments.first, let started = background[id] else { throw ProbeError("no such") }
            background[id] = nil
            return try collect(id, started.process, timeout: started.timeout, begun: Date(), into: guest)
        case "attach":
            guard arguments.count == 2, let uuid = UUID(uuidString: arguments[1]) else { throw ProbeError("usage") }
            let begun = Date()
            let configuration = try discDevice(URL(filePath: arguments[0]), uuid: uuid, work: work)
            let device = try VZUSBMassStorageDevice(configuration: configuration)
            let built = -begun.timeIntervalSinceNow
            let controller = try controller
            try onMainVoid { done in controller.attach(device: device) { done($0) } }
            return String(format: "attached %@ (built %.3f s, attached %.3f s)", uuid.uuidString, built,
                          -begun.timeIntervalSinceNow)
        case "detach":
            guard let uuid = arguments.first.flatMap(UUID.init(uuidString:)) else { throw ProbeError("usage") }
            let begun = Date()
            let controller = try controller
            let device: any VZUSBDevice = try onMain { done in
                guard let found = controller.usbDevices.first(where: { $0.uuid == uuid }) else {
                    done(.failure(ProbeError("no device \(uuid)")))
                    return
                }
                done(.success(found))
            }
            try onMainVoid { done in controller.detach(device: device) { done($0) } }
            return String(format: "detached %@ in %.3f s", uuid.uuidString, -begun.timeIntervalSinceNow)
        case "list":
            let controller = try controller
            let devices: [String] = try onMain { done in
                done(.success(controller.usbDevices.map { "\(type(of: $0)) \($0.uuid.uuidString)" }))
            }
            return "\(devices.count) device(s): \(devices.joined(separator: ", "))"
        case "save":
            let url = URL(filePath: arguments[0])
            let begun = Date()
            try onMainVoid { done in
                self.vm.pause { result in
                    if case .failure(let error) = result { done(error) } else { done(nil) }
                }
            }
            do {
                try onMainVoid { done in self.vm.saveMachineStateTo(url: url) { done($0) } }
            } catch {
                try? onMainVoid { done in self.vm.resume { _ in done(nil) } }
                return "SAVE-REFUSED: \(error)"
            }
            let saved = -begun.timeIntervalSinceNow
            try onMainVoid { done in self.vm.stop { done($0) } }
            agent = nil
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return String(format: "SAVED in %.2f s, %lld bytes, then stopped", saved, size)
        case "stop":
            let begun = Date()
            try onMainVoid { done in
                do {
                    try self.vm.requestStop()
                    done(nil)
                } catch {
                    done(error)
                }
            }
            let limit = TimeInterval(arguments.first.flatMap(Int.init) ?? 120)
            while !stopped && -begun.timeIntervalSinceNow < limit { Thread.sleep(forTimeInterval: 0.5) }
            if !stopped {
                try onMainVoid { done in self.vm.stop { done($0) } }
                agent = nil
                return String(format: "the guest did not stop in %.0f s; stopped it", limit)
            }
            agent = nil
            return String(format: "guest stopped after %.1f s", -begun.timeIntervalSinceNow)
        case "state":
            let state: VZVirtualMachine.State = try onMain { done in done(.success(self.vm.state)) }
            return "\(state.rawValue)"
        case "quit":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
            return "quitting"
        default:
            throw ProbeError("unknown verb \(verb)")
        }
    }

    func collect(_ id: String, _ process: String, timeout: Int, begun: Date, into folder: URL) throws -> String {
        let run = try connect(within: 300).finish(process, timeout: timeout)
        try run.stdout.write(to: folder.appending(path: "\(id).out"))
        try run.stderr.write(to: folder.appending(path: "\(id).err"))
        return "\(run.status) after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s, "
            + "out \(run.stdout.count) B, err \(run.stderr.count) B"
    }
}

// MARK: - Modes

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("usage: config <bundle> [options] | run <bundle> <work> [options]") }
switch arguments[1] {
case "config":
    do {
        let machine = try Machine(URL(filePath: arguments[2]))
        let options = try Options(arguments.dropFirst(3))
        let work = FileManager.default.temporaryDirectory.appending(path: "fx04-disc-config-\(getpid())")
        let configuration = try configuration(for: machine, options: options, work: work, console: nil)
        try configuration.validate()
        try configuration.validateSaveRestoreSupport()
        say("\(machine.system) \(arguments.dropFirst(3).joined(separator: " ")): valid, save and restore supported")
        try? FileManager.default.removeItem(at: work)
    } catch {
        fail("\(error)")
    }
case "run":
    guard arguments.count >= 4 else { fail("usage: run <bundle> <work> [options]") }
    do {
        let machine = try Machine(URL(filePath: arguments[2]))
        let options = try Options(arguments.dropFirst(4))
        let work = URL(filePath: arguments[3])
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let runner = Runner(machine: machine, options: options, work: work)
        say("pid \(getpid()) \(machine.system) \(arguments.dropFirst(4).joined(separator: " "))")
        DispatchQueue.main.async { runner.boot() }
        withExtendedLifetime(runner) { RunLoop.main.run() }
    } catch {
        fail("\(error)")
    }
default:
    fail("unknown mode \(arguments[1])")
}

// Sound probes: a macOS clone's bundle on Virtualization.framework with the design's sound devices, the guest agent
// over vsock, and Core Audio's process objects on the Mac. Evidence, not product code.
//
// mg14-sound config <bundle>                                  validate() and validateSaveRestoreSupport() per variant
// mg14-sound synthetic-config <folder>                        the same on a new Mac platform, without a machine
// mg14-sound run <bundle> <variant> <work> [restore=<file>]   boots, or restores and resumes, then runs <work>/cmd
// mg14-sound coreaudio [interval ms]                          Core Audio's process objects and default devices
// mg14-sound mic-status                                       this process's microphone authorization, never asked
//
// Variants: none (no audio device), play (one device: an input stream without a source, an output stream to the Mac's
// default output), muted (the same device without a sink), split (two devices: input without a source, output with
// the sink). No variant has a VZHostAudioInputStreamSource: the harness never opens the Mac's input.
import AVFoundation
import CoreAudio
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

// MARK: - The bundle

struct Machine {
    let root: URL
    let cpuCount: Int
    let memorySize: UInt64
    let width: Int
    let height: Int
    let pixelsPerInch: Int
    let macAddress: String
    let user: String
    let agentAnsweredInLastRun: Bool

    init(_ root: URL) throws {
        self.root = root
        let data = try Data(contentsOf: root.appending(path: "config.json"))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "mg14", code: 1, userInfo: [NSLocalizedDescriptionKey: "config.json is no object"])
        }
        guard (json["operatingSystem"] as? String) == "macOS" else {
            throw NSError(domain: "mg14", code: 2, userInfo: [NSLocalizedDescriptionKey: "not a macOS machine"])
        }
        cpuCount = json["cpuCount"] as? Int ?? 4
        memorySize = (json["memorySize"] as? NSNumber)?.uint64Value ?? 8 << 30
        let display = json["display"] as? [String: Any] ?? [:]
        width = display["width"] as? Int ?? 1920
        height = display["height"] as? Int ?? 1200
        let scale = display["scale"] as? Int ?? 1
        pixelsPerInch = display["pixelsPerInch"] as? Int ?? 80 * scale
        func find(_ key: String, in value: Any?) -> String? {
            if let object = value as? [String: Any] {
                if let found = object[key] as? String { return found }
                for child in object.values { if let found = find(key, in: child) { return found } }
            }
            return nil
        }
        guard let mac = find("macAddress", in: json["network"]) else {
            throw NSError(domain: "mg14", code: 3, userInfo: [NSLocalizedDescriptionKey: "no MAC address"])
        }
        macAddress = mac
        user = (json["account"] as? [String: Any])?["user"] as? String ?? ""
        agentAnsweredInLastRun = json["agentAnsweredInLastRun"] as? Bool ?? false
    }
}

let variants = ["none", "play", "muted", "split"]

func soundDevices(_ variant: String) -> [VZAudioDeviceConfiguration] {
    switch variant {
    case "none":
        return []
    case "play", "muted":
        let device = VZVirtioSoundDeviceConfiguration()
        let input = VZVirtioSoundDeviceInputStreamConfiguration()
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        if variant == "play" { output.sink = VZHostAudioOutputStreamSink() }
        device.streams = [input, output]
        return [device]
    case "split":
        let inputDevice = VZVirtioSoundDeviceConfiguration()
        inputDevice.streams = [VZVirtioSoundDeviceInputStreamConfiguration()]
        let outputDevice = VZVirtioSoundDeviceConfiguration()
        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        output.sink = VZHostAudioOutputStreamSink()
        outputDevice.streams = [output]
        return [inputDevice, outputDevice]
    default:
        fail("unknown variant \(variant)")
    }
}

// The devices VirtualMachineConfigurationBuilder gives a macOS machine whose agent answered in its last run, with the
// variant's sound devices added.
func configuration(for machine: Machine, variant: String) throws -> VZVirtualMachineConfiguration {
    let configuration = VZVirtualMachineConfiguration()
    configuration.cpuCount = machine.cpuCount
    if let gib = ProcessInfo.processInfo.environment["MG14_MEMORY_GIB"].flatMap(UInt64.init) {
        configuration.memorySize = gib << 30
    } else {
        configuration.memorySize = machine.memorySize
    }
    configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    let platform = VZMacPlatformConfiguration()
    guard
        let model = VZMacHardwareModel(
            dataRepresentation: try Data(contentsOf: machine.root.appending(path: "hardware-model.bin"))),
        model.isSupported
    else { throw NSError(domain: "mg14", code: 4, userInfo: [NSLocalizedDescriptionKey: "hardware model"]) }
    platform.hardwareModel = model
    platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: machine.root.appending(path: "auxiliary-storage.bin"))
    guard
        let identifier = VZMacMachineIdentifier(
            dataRepresentation: try Data(contentsOf: machine.root.appending(path: "machine-identifier.bin")))
    else { throw NSError(domain: "mg14", code: 5, userInfo: [NSLocalizedDescriptionKey: "machine identifier"]) }
    platform.machineIdentifier = identifier
    configuration.platform = platform
    configuration.bootLoader = VZMacOSBootLoader()
    let disk = try VZDiskImageStorageDeviceAttachment(
        url: machine.root.appending(path: "disk.img"), readOnly: false, cachingMode: .cached,
        synchronizationMode: .full)
    configuration.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
    let network = VZVirtioNetworkDeviceConfiguration()
    guard let mac = VZMACAddress(string: machine.macAddress) else {
        throw NSError(domain: "mg14", code: 6, userInfo: [NSLocalizedDescriptionKey: "MAC address"])
    }
    network.macAddress = mac
    network.attachment = VZNATNetworkDeviceAttachment()
    configuration.networkDevices = [network]
    let graphics = VZMacGraphicsDeviceConfiguration()
    graphics.displays = [
        VZMacGraphicsDisplayConfiguration(
            widthInPixels: machine.width, heightInPixels: machine.height, pixelsPerInch: machine.pixelsPerInch)
    ]
    configuration.graphicsDevices = [graphics]
    configuration.keyboards = [VZMacKeyboardConfiguration()]
    configuration.pointingDevices = [VZMacTrackpadConfiguration()]
    let shares = VZVirtioFileSystemDeviceConfiguration(tag: "osmates")
    shares.share = VZMultipleDirectoryShare()
    configuration.directorySharingDevices = [shares]
    configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    configuration.audioDevices = soundDevices(variant)
    return configuration
}

// MARK: - Core Audio

func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ empty: T) -> T? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = empty
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}

func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr else { return [] }
    return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    guard let value: CFString? = property(object, selector, nil), let value else { return "-" }
    return value as String
}

func deviceName(_ device: AudioObjectID) -> String {
    device == 0 ? "none" : "\(device) \(text(device, kAudioObjectPropertyName))"
}

func processPath(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "?" }
    return String(cString: buffer)
}

func defaults() -> String {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let output = property(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)) ?? 0
    let input = property(system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0)) ?? 0
    return "default output \(deviceName(output)); default input \(deviceName(input))"
}

// Processes that run input or output, and every process object of Virtualization.framework or of this harness.
func processLine() -> String {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var parts: [String] = []
    for process in objects(system, kAudioHardwarePropertyProcessObjectList) {
        let pid = property(process, kAudioProcessPropertyPID, pid_t(0)) ?? 0
        let bundle = text(process, kAudioProcessPropertyBundleID)
        let input = property(process, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0
        let output = property(process, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0
        let path = processPath(pid)
        let watched = bundle.contains("Virtualization") || path.contains("Virtualization") || path.contains("mg14")
        guard input != 0 || output != 0 || watched else { continue }
        let outputs = objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
        let inputs = objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        parts.append(
            "pid \(pid) \(bundle) \((path as NSString).lastPathComponent) out=\(output) in=\(input) "
                + "outDevices=\(outputs) inDevices=\(inputs)")
    }
    return parts.sorted().joined(separator: " | ")
}

func watchCoreAudio(intervalMs: Int) -> Never {
    say("watching every \(intervalMs) ms; \(defaults())")
    var last = ""
    var lastDefaults = defaults()
    var tick = 0
    while true {
        let now = defaults()
        if now != lastDefaults {
            say(now)
            lastDefaults = now
        }
        let line = processLine()
        if line != last || tick % Int(60_000 / intervalMs) == 0 {
            say(line.isEmpty ? "no process runs IO" : line)
            last = line
        }
        tick += 1
        usleep(useconds_t(intervalMs * 1000))
    }
}

// MARK: - The guest agent (ADR-0032 frames, JSON-RPC 2.0)

func hexID() -> String { String((0..<16).map { _ in "0123456789abcdef".randomElement()! }) }

struct AgentError: Error, CustomStringConvertible {
    let description: String
}

final class Agent {
    let connection: VZVirtioSocketConnection
    let fd: Int32
    var nextID = 1
    var buffer = Data()
    let epoch = hexID()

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
                    throw AgentError(description: "write: \(String(cString: strerror(errno)))")
                }
                sent += n
            }
        }
    }

    private func fill(_ count: Int, deadline: Date) throws {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while buffer.count < count {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { throw AgentError(description: "timed out") }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(left, 1) * 1000))
            if ready < 0 {
                if errno == EINTR { continue }
                throw AgentError(description: "poll: \(String(cString: strerror(errno)))")
            }
            if ready == 0 { continue }
            let n = read(fd, &chunk, chunk.count)
            if n == 0 { throw AgentError(description: "the agent closed the connection") }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw AgentError(description: "read: \(String(cString: strerror(errno)))")
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    private func readMessage(deadline: Date) throws -> (json: [String: Any], data: Data) {
        try fill(8, deadline: deadline)
        let header = [UInt8](buffer.prefix(8))
        let jsonLength = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
        let dataLength = Int(header[4]) << 24 | Int(header[5]) << 16 | Int(header[6]) << 8 | Int(header[7])
        guard jsonLength <= 1 << 20, dataLength <= 1 << 20 else { throw AgentError(description: "frame too large") }
        try fill(8 + jsonLength + dataLength, deadline: deadline)
        let start = buffer.startIndex
        let json = buffer.subdata(in: start + 8..<start + 8 + jsonLength)
        let data = buffer.subdata(in: start + 8 + jsonLength..<start + 8 + jsonLength + dataLength)
        buffer = Data(buffer.dropFirst(8 + jsonLength + dataLength))
        guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw AgentError(description: "a message that is no object")
        }
        return (object, data)
    }

    func call(_ method: String, _ params: [String: Any], data: Data = Data(), timeout: TimeInterval = 30) throws
        -> (result: [String: Any], data: Data)
    {
        let id = nextID
        nextID += 1
        let request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let json = try JSONSerialization.data(withJSONObject: request)
        var frame = Data()
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(json)
        frame.append(data)
        try write(frame)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let message = try readMessage(deadline: deadline)
            guard (message.json["id"] as? Int) == id else { continue }
            if let error = message.json["error"] as? [String: Any] {
                throw AgentError(description: "\(method): \(error["code"] ?? "?") \(error["message"] ?? "")")
            }
            return (message.json["result"] as? [String: Any] ?? [:], message.data)
        }
    }

    struct Run {
        var status: [String: Any] = [:]
        var stdout = Data()
        var stderr = Data()
    }

    func start(_ id: String, script: String, as who: String, timeout: Int) throws -> String {
        var params: [String: Any] = ["id": id, "argv": ["/bin/sh", "-c", script], "timeoutMs": timeout * 1000]
        if who.hasPrefix("user:") { params["user"] = String(who.dropFirst(5)) }
        if who.hasPrefix("desktop:") {
            params["user"] = String(who.dropFirst(8))
            params["desktop"] = true
        }
        let started = try call("process/start", params)
        guard let process = started.result["process"] as? String else { throw AgentError(description: "no process") }
        return process
    }

    func finish(_ process: String, timeout: Int) throws -> Run {
        var run = Run()
        var offsets = ["stdout": 0, "stderr": 0]
        var ended = ["stdout": false, "stderr": false]
        let deadline = Date().addingTimeInterval(TimeInterval(timeout + 30))
        while Date() < deadline {
            for stream in ["stdout", "stderr"] where !ended[stream]! {
                let output = try call(
                    "process/output",
                    ["process": process, "stream": stream, "offset": offsets[stream]!, "max": 512 * 1024, "waitMs": 500])
                if stream == "stdout" { run.stdout.append(output.data) } else { run.stderr.append(output.data) }
                offsets[stream]! += output.data.count
                if output.result["end"] as? Bool == true { ended[stream] = true }
            }
            let status = try call("process/wait", ["process": process, "waitMs": 500]).result
            if status["running"] as? Bool == false, ended["stdout"]!, ended["stderr"]! {
                run.status = status
                _ = try? call("process/release", ["process": process])
                return run
            }
        }
        throw AgentError(description: "the process did not end in time")
    }

    func readFile(_ path: String) throws -> Data {
        var data = Data()
        while true {
            let chunk = try call("file/read", ["path": path, "offset": data.count, "length": 512 * 1024])
            data.append(chunk.data)
            if chunk.result["eof"] as? Bool == true || chunk.data.isEmpty { return data }
        }
    }
}

// MARK: - A run

final class Runner: NSObject, VZVirtualMachineDelegate {
    let machine: Machine
    let variant: String
    let work: URL
    var vm: VZVirtualMachine!
    var agent: Agent?
    var background: [String: String] = [:]
    var stopped = false

    init(machine: Machine, variant: String, work: URL) {
        self.machine = machine
        self.variant = variant
        self.work = work
    }

    // VZ wants its machine's queue, the main one here; commands run on a thread of their own.
    func onMainVoid(_ body: @escaping (@escaping ((any Error)?) -> Void) -> Void) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var failure: (any Error)?
        DispatchQueue.main.async {
            body { error in
                failure = error
                semaphore.signal()
            }
        }
        semaphore.wait()
        if let failure { throw failure }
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

    func boot(restore: URL?) {
        do {
            let configuration = try configuration(for: machine, variant: variant)
            try configuration.validate()
            vm = VZVirtualMachine(configuration: configuration)
            vm.delegate = self
        } catch {
            fail("configuration \(variant): \(error)")
        }
        let begun = Date()
        if let restore {
            vm.restoreMachineStateFrom(url: restore) { error in
                if let error {
                    say("restore failed after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s: \(error)")
                    exit(3)
                }
                say("restored in \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s")
                self.vm.resume { result in
                    switch result {
                    case .success: say("resumed with \(self.variant) after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s")
                    case .failure(let error): say("resume failed: \(error)"); exit(3)
                    }
                    self.serve()
                }
            }
        } else {
            vm.start { result in
                switch result {
                case .success: say("started with \(self.variant)")
                case .failure(let error): say("start failed: \(error)"); exit(3)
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
                        done(.failure(AgentError(description: "no socket device")))
                        return
                    }
                    device.connect(toPort: 1023) { done($0.mapError { $0 as any Error }) }
                }
            }
            if case .success(let connection) = attempt {
                let candidate = Agent(connection)
                if let hello = try? candidate.call("hello", ["version": 2], timeout: 10) {
                    let identity = hello.result["identity"] as? [String: Any] ?? [:]
                    say("agent answered after \(String(format: "%.1f", -begun.timeIntervalSinceNow)) s: \(identity)")
                    agent = candidate
                    return candidate
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw AgentError(description: "no agent in \(Int(seconds)) s")
    }

    func serve() {
        Thread.detachNewThread { self.commandLoop() }
    }

    func commandLoop() {
        let file = work.appending(path: "cmd")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        try? FileManager.default.createDirectory(at: work.appending(path: "guest"), withIntermediateDirectories: true)
        var done = 0
        while true {
            let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
            while done < lines.count {
                let words = lines[done].split(separator: " ").map(String.init)
                done += 1
                guard let number = words.first, words.count >= 2 else { continue }
                do {
                    let answer = try execute(words[1], Array(words.dropFirst(2)))
                    say("DONE \(number) \(words[1]) \(answer)")
                } catch {
                    say("FAIL \(number) \(words[1]) \(error)")
                }
            }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    func execute(_ verb: String, _ arguments: [String]) throws -> String {
        let guest = work.appending(path: "guest")
        switch verb {
        case "connect":
            _ = try connect(within: TimeInterval(arguments.first.flatMap(Int.init) ?? 300))
            return "connected"
        case "sh", "bg":
            // sh <id> <root|user:name|desktop:name> <timeout s> <script file>
            guard arguments.count == 4, let timeout = Int(arguments[2]) else { throw AgentError(description: "usage") }
            let script = try String(contentsOf: URL(filePath: arguments[3]), encoding: .utf8)
            let agent = try connect(within: 300)
            let begun = Date()
            let process = try agent.start(hexID(), script: script, as: arguments[1], timeout: timeout)
            if verb == "bg" {
                background[arguments[0]] = process
                return "started \(process)"
            }
            return try collect(arguments[0], process, timeout: timeout, begun: begun, into: guest)
        case "reap":
            guard let id = arguments.first, let process = background[id] else { throw AgentError(description: "no such") }
            background[id] = nil
            return try collect(id, process, timeout: 3600, begun: Date(), into: guest)
        case "reapid":
            // reapid <id> <process>: a process an earlier harness run started, before a save
            return try collect(arguments[0], arguments[1], timeout: 3600, begun: Date(), into: guest)
        case "pull":
            let data = try connect(within: 300).readFile(arguments[0])
            try data.write(to: URL(filePath: arguments[1]))
            return "\(data.count) bytes"
        case "tree":
            // tree <id> <screen|focused> [depth]
            var params: [String: Any] = ["scope": arguments[1], "epoch": try connect(within: 300).epoch]
            if arguments.count > 2, let depth = Int(arguments[2]) { params["maxDepth"] = depth }
            let reply = try connect(within: 300).call("accessibility/tree", params, timeout: 30)
            let json = try JSONSerialization.data(withJSONObject: reply.result, options: [.prettyPrinted, .sortedKeys])
            try json.write(to: guest.appending(path: "\(arguments[0]).tree.json"))
            return "\(json.count) bytes"
        case "act":
            // act <ref> <action>
            let agent = try connect(within: 300)
            let reply = try agent.call(
                "accessibility/act", ["ref": arguments[0], "action": arguments[1], "epoch": agent.epoch], timeout: 30)
            return "\(reply.result)"
        case "validate":
            let configuration = try configuration(for: machine, variant: variant)
            try configuration.validateSaveRestoreSupport()
            return "save and restore supported with \(variant)"
        case "save":
            // pause, save, stop: what a suspend does
            let url = URL(filePath: arguments[0])
            let begun = Date()
            try onMainVoid { done in
                self.vm.pause { result in
                    if case .failure(let error) = result { done(error) } else { done(nil) }
                }
            }
            let paused = -begun.timeIntervalSinceNow
            try onMainVoid { done in self.vm.saveMachineStateTo(url: url) { done($0) } }
            let saved = -begun.timeIntervalSinceNow
            try onMainVoid { done in self.vm.stop { done($0) } }
            agent = nil
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            return String(format: "paused %.2f s, saved %.2f s, stopped %.2f s, %lld bytes", paused, saved,
                          -begun.timeIntervalSinceNow, size)
        case "stop":
            // The agent's power/off, as osmatesd stops a macOS guest (ADR-0049); the framework's request without it.
            let begun = Date()
            if let agent, (try? agent.call("power/off", [:], timeout: 15)) != nil {
                say("power/off accepted")
            } else {
                try onMainVoid { done in
                    do {
                        try self.vm.requestStop()
                        done(nil)
                    } catch {
                        done(error)
                    }
                }
            }
            let limit = TimeInterval(arguments.first.flatMap(Int.init) ?? 180)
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
            throw AgentError(description: "unknown verb \(verb)")
        }
    }

    func collect(_ id: String, _ process: String, timeout: Int, begun: Date, into folder: URL) throws -> String {
        let run = try connect(within: 300).finish(process, timeout: timeout)
        try run.stdout.write(to: folder.appending(path: "\(id).out"))
        try run.stderr.write(to: folder.appending(path: "\(id).err"))
        let status = run.status.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        return "\(status) after \(String(format: "%.2f", -begun.timeIntervalSinceNow)) s, out \(run.stdout.count) B, "
            + "err \(run.stderr.count) B"
    }
}

// MARK: - Modes

func validateVariants(_ machine: Machine) {
    say("cpu \(machine.cpuCount), memory \(machine.memorySize >> 30) GiB, display \(machine.width)x\(machine.height) "
        + "at \(machine.pixelsPerInch) ppi, MAC \(machine.macAddress), account \(machine.user), "
        + "agentAnsweredInLastRun \(machine.agentAnsweredInLastRun)")
    for variant in variants {
        do {
            let configuration = try configuration(for: machine, variant: variant)
            try configuration.validate()
            do {
                try configuration.validateSaveRestoreSupport()
                say("\(variant): valid, save and restore supported")
            } catch {
                say("\(variant): valid, save and restore NOT supported: \(error)")
            }
        } catch {
            say("\(variant): invalid: \(error)")
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { fail("usage: config|run|coreaudio|mic-status") }

switch arguments[1] {
case "config":
    let machine: Machine
    do { machine = try Machine(URL(filePath: arguments[2])) } catch { fail("\(error)") }
    validateVariants(machine)
case "synthetic-config":
    // A Mac platform from the catalog entry of Apple's latest supported restore image (nothing downloaded but the
    // catalog), a new auxiliary storage and an empty disk in <folder>: the variants checked without a machine.
    let folder = URL(filePath: arguments[2])
    VZMacOSRestoreImage.fetchLatestSupported { result in
        switch result {
        case .failure(let error):
            fail("catalog: \(error)")
        case .success(let image):
            guard let requirements = image.mostFeaturefulSupportedConfiguration else { fail("no supported configuration") }
            let version = image.operatingSystemVersion
            say("restore image \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) \(image.buildVersion)")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try requirements.hardwareModel.dataRepresentation.write(to: folder.appending(path: "hardware-model.bin"))
                try VZMacMachineIdentifier().dataRepresentation.write(to: folder.appending(path: "machine-identifier.bin"))
                _ = try VZMacAuxiliaryStorage(
                    creatingStorageAt: folder.appending(path: "auxiliary-storage.bin"),
                    hardwareModel: requirements.hardwareModel, options: [.allowOverwrite])
                let disk = folder.appending(path: "disk.img")
                FileManager.default.createFile(atPath: disk.path, contents: nil)
                let handle = try FileHandle(forWritingTo: disk)
                try handle.truncate(atOffset: 1 << 30)
                try handle.close()
                let config: [String: Any] = [
                    "operatingSystem": "macOS", "cpuCount": requirements.minimumSupportedCPUCount,
                    "memorySize": requirements.minimumSupportedMemorySize,
                    "display": ["width": 1920, "height": 1200],
                    "network": ["nat": ["macAddress": VZMACAddress.randomLocallyAdministered().string]],
                    "account": ["user": "probe"],
                ]
                try JSONSerialization.data(withJSONObject: config).write(to: folder.appending(path: "config.json"))
                validateVariants(try Machine(folder))
            } catch {
                fail("\(error)")
            }
            exit(0)
        }
    }
    RunLoop.main.run()
case "run":
    guard arguments.count >= 5 else { fail("usage: run <bundle> <variant> <work> [restore=<file>]") }
    let machine: Machine
    do { machine = try Machine(URL(filePath: arguments[2])) } catch { fail("\(error)") }
    guard machine.agentAnsweredInLastRun else { fail("boot it on main first: its next cold boot carries the tools") }
    let restore = arguments.dropFirst(5).first { $0.hasPrefix("restore=") }.map { URL(filePath: String($0.dropFirst(8))) }
    let runner = Runner(machine: machine, variant: arguments[3], work: URL(filePath: arguments[4]))
    say("pid \(getpid()), \(defaults())")
    DispatchQueue.main.async { runner.boot(restore: restore) }
    withExtendedLifetime(runner) { RunLoop.main.run() }
case "coreaudio":
    watchCoreAudio(intervalMs: arguments.count > 2 ? Int(arguments[2]) ?? 250 : 250)
case "mic-status":
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    let names: [AVAuthorizationStatus: String] = [
        .notDetermined: "notDetermined", .restricted: "restricted", .denied: "denied", .authorized: "authorized",
    ]
    say("AVCaptureDevice audio authorization: \(names[status] ?? "\(status.rawValue)")")
    let permission = AVAudioApplication.shared.recordPermission
    let permissions: [AVAudioApplication.recordPermission: String] = [
        .undetermined: "undetermined", .denied: "denied", .granted: "granted",
    ]
    say("AVAudioApplication recordPermission: \(permissions[permission] ?? "\(permission.rawValue)")")
    say(defaults())
default:
    fail("unknown mode \(arguments[1])")
}

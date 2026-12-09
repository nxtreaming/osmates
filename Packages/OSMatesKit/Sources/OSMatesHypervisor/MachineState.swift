import Darwin
import Foundation
import OSMatesDomain

// What a machine saves beside its memory, in a binary property list, so that the GIC's data and the registers stay raw
// (ADR-0064). The host writes it, and a restore still checks every value, as a file can be damaged or edited.
struct MachineState: Codable, Equatable, Sendable {
    // Nothing is released yet, so a change of shape changes the format without a new number (ADR-0064).
    static let currentFormat = 1

    var format = Self.currentFormat
    // The SHA-256 of the engine's sources of the build that saved it; before 1.0 another revision is another format
    // (ADR-0093 point 12).
    var engineRevision: String? = nil
    var savedAt: Date
    // The host's macOS build, for the machine's listing and for a framework that refuses the GIC's data.
    var hostBuild: String
    var processor: ProcessorIdentity
    // The guest's virtual counter, which stood still from the hold on.
    var guestCounter: UInt64
    // How many times the machine had reset, which each vCPU's power state counts from.
    var resets: Int
    var interruptController: InterruptController.SavedState
    var cpus: [VirtualCPU.SavedState]
    // The state probe's has none.
    var machine: Machine? = nil

    struct Machine: Codable, Equatable, Sendable {
        var shape: Shape
        // The memory bus's, in its order: the PCI host holds its functions, and the USB controller its devices.
        var devices: [DeviceState]
        // One a display, in order (ADR-0188).
        var displays: [MachineDisplay.SavedState] = []
        var generation: GenerationCounter.SavedState?

        // The restore builds the GPU the save had (ADR-0248).
        var hasAcceleratedGPU: Bool {
            devices.contains { device in
                guard case .pciHost(let host) = device else { return false }
                return host.functions.values.contains {
                    if case .acceleratedGPU = $0 { true } else { false }
                }
            }
        }

        var tpmVolatileState: Data? {
            devices.lazy.compactMap { device -> Data? in
                switch device {
                case .tpm(let fifo): fifo.volatileState
                case .tpmCRB(let crb): crb.volatileState
                default: nil
                }
            }.first
        }
    }

    struct Disk: Codable, Equatable, Sendable {
        var isReadOnly: Bool
    }

    // The machine's shape. The display's size is not part of it: the restored display keeps the size it had, and the
    // machine's configuration follows.
    struct Shape: Codable, Equatable, Sendable {
        var cpuCount: Int
        var memorySize: UInt64
        var disks: [Disk]
        // DVD drives, whose discs a restore reconciles (ADR-0152).
        var discDrives: Int
        // A Windows machine on the engine may have more than one (ADR-0188).
        var displays: Int
        var macAddress: String?
        var hasTPM: Bool
        var hasGenerationCounter: Bool
        // The SHA-256 of the firmware, which the guest's memory holds parts of.
        var firmware: Data
        // Its vCPUs ran at EL2, whose registers it holds; absent without it (ADR-0205).
        var nestedVirtualization: Bool? = nil

        func problems(on machine: Shape) -> [String] {
            var problems: [String] = []
            func differs<Value: Equatable>(_ what: String, _ saved: Value, _ here: Value, _ text: (Value) -> String) {
                if saved != here {
                    problems.append("it was saved with \(text(saved)) \(what), and the machine has \(text(here))")
                }
            }
            differs("vCPUs", cpuCount, machine.cpuCount) { "\($0)" }
            differs("bytes of memory", memorySize, machine.memorySize) { "\($0)" }
            differs("disks", disks, machine.disks) { disks in
                disks.isEmpty ? "no" : disks.map { $0.isReadOnly ? "a read-only one" : "one" }.joined(separator: ", ")
            }
            differs("DVD drives", discDrives, machine.discDrives) { $0 == 0 ? "no" : "\($0)" }
            if displays != machine.displays {
                let text = { (count: Int) in count == 0 ? "no display" : count == 1 ? "a display" : "\(count) displays"
                }
                problems.append("it was saved with \(text(displays)), and the machine has \(text(machine.displays))")
            }
            differs("MAC address", macAddress, machine.macAddress) { $0.map { "the \($0)" } ?? "no" }
            differs("TPM", hasTPM, machine.hasTPM) { $0 ? "a" : "no" }
            differs("VM generation counter", hasGenerationCounter, machine.hasGenerationCounter) { $0 ? "a" : "no" }
            let saved = nestedVirtualization ?? false
            let here = machine.nestedVirtualization ?? false
            if saved != here {
                let text = { (on: Bool) in on ? "nested virtualization on" : "nested virtualization off" }
                problems.append("it was saved with \(text(saved)), and the machine has \(text(here))")
            }
            if firmware != machine.firmware {
                problems.append("it was saved with other firmware than the machine has")
            }
            return problems
        }
    }

    // What a restore checks the saved state against.
    struct Host: Equatable, Sendable {
        var processor: ProcessorIdentity
        var cpuCount: Int
        var interrupts: InterruptController.Layout
        // SME's streaming vector length in bytes, nil without SME.
        var streamingVectorLength: Int?
        // The system registers a new vCPU of the machine reads and takes back, by Hypervisor.framework's numbers.
        var systemRegisters: Set<UInt32>
        // With EL2, the registers of the GIC's hypervisor interface it reads and takes back (ADR-0205).
        var hypervisorInterfaceRegisters: Set<UInt32> = []
        // The engine's revision of this build.
        var engineRevision: String? = nil
        // This Mac's, whose Hypervisor.framework writes back what a save holds or not (ADR-0221).
        var macOS: HostMacOS = .everyFeature
    }

    // Another format, or another engine's: a field can change its meaning and still decode, so nothing is read further
    // (ADR-0064 point 7, ADR-0093 point 12).
    func formatProblem(engineRevision: String?) -> String? {
        guard format == Self.currentFormat else {
            return "it was saved in format \(format), and this build reads format \(Self.currentFormat)"
        }
        guard self.engineRevision == engineRevision else {
            let saved =
                self.engineRevision.map { "by engine revision \($0.prefix(12))" } ?? "by an engine without a revision"
            let here =
                engineRevision.map { "runs engine revision \($0.prefix(12))" } ?? "runs an engine without a revision"
            return "it was saved \(saved), and this build \(here)"
        }
        return nil
    }

    // Why the state cannot be restored on `host`, each reason naming what differs.
    func problems(on host: Host) -> [String] {
        if let problem = formatProblem(engineRevision: host.engineRevision) {
            return [problem]
        }
        var problems = processor.problems(on: host.processor, macOS: host.macOS)
        if cpus.count != host.cpuCount {
            problems.append("it has \(cpus.count) vCPUs and the machine \(host.cpuCount)")
        }
        for (index, cpu) in cpus.enumerated() {
            problems += cpu.problems(at: index, on: host)
            if case .on(let generation) = cpu.power, generation != resets {
                problems.append(
                    "vCPU \(index) is on from reset \(generation), and the machine had reset \(resets) times")
            }
        }
        // As in a save during a reset, which nothing would finish.
        if !cpus.contains(where: { $0.power.start(atReset: resets) != nil }) {
            problems.append("no vCPU is on or about to start")
        }
        problems += interruptController.problems(on: host.interrupts, cpuCount: cpus.count)
        return problems
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decoded(from data: Data) throws -> MachineState {
        do {
            return try PropertyListDecoder().decode(MachineState.self, from: data)
        } catch {
            throw HypervisorError.savedStateUnusable("its machine state cannot be read: \(error)")
        }
    }

    // Readable by the user only, and on permanent storage when it returns; on a failure no file is left.
    func write(to url: URL) throws {
        let data = try encoded()
        let descriptor = open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failure("cannot create", url) }
        var isComplete = false
        defer {
            close(descriptor)
            if !isComplete { unlink(url.path) }
        }
        let written = data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let result = Darwin.write(descriptor, bytes.baseAddress.map { $0 + offset }, bytes.count - offset)
                guard result > 0 else { return false }
                offset += result
            }
            return true
        }
        guard written, fcntl(descriptor, F_FULLFSYNC) != -1 else { throw Self.failure("cannot write", url) }
        isComplete = true
    }

    static func read(from url: URL) throws -> MachineState {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw HypervisorError.savedStateUnusable("cannot read \(url.path): \(error.localizedDescription)")
        }
        return try decoded(from: data)
    }

    private static func failure(_ what: String, _ url: URL) -> HypervisorError {
        .snapshotFailed("\(what) \(url.path): \(String(cString: strerror(errno)))")
    }

    // The host's macOS build, such as 26A434.
    static var currentHostBuild: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

// A register as Hypervisor.framework numbers it: the system register's encoding or the GIC register's offset.
struct RegisterValue: Codable, Equatable, Sendable {
    var id: UInt32
    var value: UInt64
}

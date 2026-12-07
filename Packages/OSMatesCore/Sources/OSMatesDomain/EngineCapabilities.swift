import Foundation

// The one table the creator, `vm info`, `vm_info`, the settings and the domain's checks read (ADR-0187).
public enum MachineCapability: String, Codable, Hashable, Sendable, CaseIterable {
    case battery
    case fiveMouseButtons
    case sound
    case memorySnapshots
    case rosetta
    case secureBoot
    case acceleratedGraphics
    // OSMates' own camera, fed by the Mac's (ADR-0198).
    case camera
    // A FIDO2 security key whose every use the person confirms on the Mac (ADR-0199).
    case securityKey
    case nestedVirtualization
}

extension VirtualMachineEngineKind {
    public static func standard(for system: GuestOperatingSystem) -> VirtualMachineEngineKind {
        switch system {
        case .windows, .freeBSD: .hypervisor
        case .linux, .macOS: .virtualization
        }
    }

    // The standard engine first.
    public static func choices(for system: GuestOperatingSystem) -> [VirtualMachineEngineKind] {
        switch system {
        case .linux: [.virtualization, .hypervisor]
        case .macOS: [.virtualization]
        case .windows, .freeBSD: [.hypervisor]
        }
    }

    // A spec file's machine without a system boots as Linux on either engine, so nil reads as Linux.
    public func capabilities(for system: GuestOperatingSystem?) -> Set<MachineCapability> {
        switch (self, system ?? .linux) {
        case (.virtualization, .linux):
            [.memorySnapshots, .rosetta, .secureBoot, .acceleratedGraphics, .nestedVirtualization]
        case (.virtualization, .macOS): [.sound, .memorySnapshots]
        case (.virtualization, .windows), (.virtualization, .freeBSD): []
        case (.hypervisor, .windows):
            [
                .battery, .fiveMouseButtons, .sound, .memorySnapshots, .secureBoot, .acceleratedGraphics, .camera,
                .securityKey, .nestedVirtualization,
            ]
        case (.hypervisor, .linux):
            [
                .battery, .fiveMouseButtons, .sound, .memorySnapshots, .acceleratedGraphics, .camera, .securityKey,
                .nestedVirtualization,
            ]
        case (.hypervisor, .macOS): [.battery, .fiveMouseButtons, .sound, .memorySnapshots]
        // acpi_cmbat(4), hms(4) and snd_uaudio(4) take the battery, the mouse and the sound device (ADR-0207).
        case (.hypervisor, .freeBSD): [.battery, .fiveMouseButtons, .sound, .memorySnapshots]
        }
    }

    public func has(_ capability: MachineCapability, for system: GuestOperatingSystem?) -> Bool {
        capabilities(for: system).contains(capability)
    }
}

// `lacks` holds only what the system's other engine would give.
public struct EngineFacts: Codable, Hashable, Sendable {
    public var engine: VirtualMachineEngineKind
    public var has: [MachineCapability]
    public var lacks: [MachineCapability]

    // What a new machine is offered, settings included.
    public init(engine: VirtualMachineEngineKind, system: GuestOperatingSystem) {
        self.init(engine: engine, system: system, offered: engine.capabilities(for: system), on: nil)
    }

    // A setting left off is not lacking; `taken` is what a setting that is on rules out, which its own line says. On a
    // Mac whose macOS lacks a feature, neither engine has what needs it (ADR-0221).
    public init(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem, settingsOn: Set<MachineCapability>,
        adding extra: Set<MachineCapability> = [], removing taken: Set<MachineCapability> = [],
        macOS: HostMacOS = .everyFeature
    ) {
        self.init(
            engine: engine, system: system, offered: engine.capabilities(for: system, on: macOS).union(extra),
            on: settingsOn, macOS: macOS)
        has.removeAll(where: taken.contains)
    }

    // What the template's machine gets on its engine on this Mac, against what its other engine gives it there: sound
    // as the template has it, Secure Boot where the template takes it (ADR-0223).
    public init(template: MachineTemplate, host: HostCapacity) {
        let mine = Self.offered(template, host: host)
        let anywhere = template.engines.compactMap(template.on).reduce(into: Set<MachineCapability>()) {
            $0.formUnion(Self.offered($1, host: host))
        }
        engine = template.engine
        has = MachineCapability.allCases.filter(mine.contains)
        lacks = MachineCapability.allCases.filter { anywhere.contains($0) && !mine.contains($0) }
    }

    private init(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem, offered: Set<MachineCapability>,
        on settings: Set<MachineCapability>?, macOS: HostMacOS = .everyFeature
    ) {
        let has = settings.map { on in offered.filter { !$0.isSetting || on.contains($0) } } ?? offered
        let anywhere = VirtualMachineEngineKind.choices(for: system).reduce(into: Set<MachineCapability>()) {
            $0.formUnion($1.capabilities(for: system, on: macOS))
        }
        self.engine = engine
        self.has = MachineCapability.allCases.filter(has.contains)
        lacks = MachineCapability.allCases.filter { anywhere.contains($0) && !offered.contains($0) }
    }

    private static func offered(_ template: MachineTemplate, host: HostCapacity) -> Set<MachineCapability> {
        var offered = Set(
            MachineCapability.allCases.filter { host.offers($0, engine: template.engine, system: template.system) })
        if template.sound { offered.insert(.sound) }
        if !template.takesSecureBoot { offered.remove(.secureBoot) }
        return offered
    }
}

extension EngineFacts {
    // The app says only what choosing an engine changes.
    public func distinguishing(for system: GuestOperatingSystem, macOS: HostMacOS = .everyFeature) -> EngineFacts {
        let everywhere = VirtualMachineEngineKind.choices(for: system).reduce(Set(MachineCapability.allCases)) {
            $0.intersection($1.capabilities(for: system, on: macOS))
        }
        var facts = self
        facts.has = has.filter { !everywhere.contains($0) }
        return facts
    }

    // The template on each of its engines on this Mac (ADR-0223).
    public func distinguishing(for template: MachineTemplate, host: HostCapacity) -> EngineFacts {
        let everywhere = template.engines.compactMap(template.on).reduce(Set(MachineCapability.allCases)) {
            $0.intersection(Self.offered($1, host: host))
        }
        var facts = self
        facts.has = has.filter { !everywhere.contains($0) }
        return facts
    }
}

extension VirtualMachineEngineKind {
    // The table less what this Mac's macOS lacks (ADR-0221).
    public func capabilities(for system: GuestOperatingSystem?, on macOS: HostMacOS) -> Set<MachineCapability> {
        capabilities(for: system).filter { capability in
            capability.macOSFeature(engine: self, system: system).map(macOS.has) ?? true
        }
    }
}

extension MachineCapability {
    // The macOS feature a capability needs on an engine, where the engine's table alone does not decide (ADR-0221).
    public func macOSFeature(engine: VirtualMachineEngineKind, system: GuestOperatingSystem?) -> MacOSFeature? {
        switch (self, engine, system ?? .linux) {
        case (.acceleratedGraphics, .virtualization, .linux): .linuxGraphicsOnVirtualization
        case (.secureBoot, .virtualization, .linux): .linuxSecureBootOnVirtualization
        default: nil
        }
    }

    public var isSetting: Bool {
        switch self {
        case .rosetta, .secureBoot, .acceleratedGraphics, .camera, .securityKey, .nestedVirtualization: true
        case .battery, .fiveMouseButtons, .sound, .memorySnapshots: false
        }
    }

    public var spoken: String {
        switch self {
        case .battery: "the Mac's battery"
        case .fiveMouseButtons: "back and forward mouse buttons"
        case .sound: "sound"
        case .memorySnapshots: "snapshots with memory and suspend"
        case .rosetta: "Rosetta"
        case .secureBoot: "Secure Boot"
        case .acceleratedGraphics: "3D acceleration"
        case .camera: "a camera"
        case .securityKey: "a security key"
        case .nestedVirtualization: "nested virtualization"
        }
    }
}

extension VirtualMachineEngineKind {
    public var spoken: String {
        switch self {
        case .virtualization: "Apple Virtualization"
        case .hypervisor: "the OSMates engine"
        }
    }
}

extension EngineFacts {
    public var summary: String {
        func list(_ capabilities: [MachineCapability]) -> String {
            let words = capabilities.map(\.spoken)
            guard let last = words.last, words.count > 1 else { return words.joined() }
            return words.dropLast().joined(separator: ", ") + " and " + last
        }
        var text = "It runs on \(engine.spoken)"
        if !has.isEmpty {
            text += ", with \(list(has))"
        }
        if !lacks.isEmpty {
            text += (has.isEmpty ? ", " : "; ") + "without \(list(lacks))"
        }
        return text + "."
    }
}

// The engine's EDK2 has no Secure Boot, so its bundle keeps its own firmware and variable store (ADR-0187); Apple
// Virtualization's needs macOS 27 (ADR-0221).
public struct LinuxCreationPlan: Hashable, Sendable {
    public var firmware: FirmwarePackage?
    public var console: LinuxConsole
    public var setsSecureBoot: Bool

    public init(engine: VirtualMachineEngineKind, host: HostCapacity) {
        firmware = engine == .hypervisor ? .edk2 : nil
        console = LinuxConsole(engine: engine)
        setsSecureBoot = host.offers(.secureBoot, engine: engine, system: .linux)
    }
}

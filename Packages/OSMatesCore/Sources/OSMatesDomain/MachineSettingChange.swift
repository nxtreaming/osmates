import Foundation

// osmatesd checks it, the running machine's worker applies it, and then osmatesd records it (ADR-0045). Hardware and
// the network change only while the machine is stopped, the snapshot policy and recording at any time (ADR-0079,
// ADR-0101), forwards while it runs too (ADR-0084), and an engine machine's processor name while it is stopped
// (ADR-0096); an engine machine's mute and microphone while it runs too (ADR-0099), a macOS machine's at any time, from
// its next start (ADR-0144), whether a machine keeps the Mac awake on either engine (ADR-0109), whether it starts at
// login at any time (ADR-0123), a Linux machine's Rosetta while it is stopped, as it adds a device (ADR-0134), its
// egress policy while it runs too, which the worker applies by its run's path (ADR-0086), the disc in a drive while it
// runs or is shut down, never suspended (ADR-0152), a Linux or Windows machine's 3D acceleration while it is stopped,
// as it changes its GPU (ADR-0157, ADR-0193), whether its watchdog restarts it at any time (ADR-0158), a library
// machine's credential grants at any time, which only osmatesd makes (ADR-0160), and a Linux machine's Secure Boot
// while it is stopped, as the worker sets its variable store at a cold start (ADR-0167). An engine machine's camera,
// and the Mac's camera that feeds it, at any time, which a running machine's worker applies first (ADR-0198), an engine
// machine's security key while it is stopped, as the worker opens its passkeys at a start (ADR-0199), and nested
// virtualization while it is stopped, on a Mac whose engine offers it (ADR-0205). A name at any time, which a running
// machine's worker takes for its windows' titles, and a host name while it is shut down (ADR-0235). Whether a Windows
// machine's apps get launchers at any time, which a running machine's worker follows (ADR-0249 point 15).
public enum MachineSettingChange: Codable, Hashable, Sendable {
    // Either or both; nil keeps the one there is.
    case rename(name: String?, hostName: String?)
    case clipboard(ClipboardSharing)
    // Files dragged across a Windows or macOS guest's window (ADR-0243).
    case dragAndDrop(Bool)
    // A Windows machine on the engine: its apps' launchers in Applications (ADR-0249 point 15).
    case appLaunchers(Bool)
    // Adds a share, or replaces the one of its name (ADR-0043).
    case share(SharedFolder)
    case unshare(name: String)
    // Only the flag of the share of that name, whose folder osmatesd keeps as it has it.
    case shareReadOnly(name: String, readOnly: Bool)
    // How Command reaches a Windows or Linux guest from its window (ADR-0054).
    case shortcuts(ShortcutProfile)
    case cpuCount(Int)
    case memorySize(UInt64)
    // A fixed address on a shared or host-only network, which its record keeps (ADR-0148 point 8, amended); nil leaves
    // the address to the network's DHCP. The interface a shared network sends through is its record's too, and nil
    // keeps the one it has (ADR-0078, amended 2026-12-08).
    case network(NetworkChoice, address: IPv4Address? = nil, interface: NetworkInterfaceChoice? = nil)
    case processorName(String)
    // Only the fields the edit gives (ADR-0079).
    case snapshotPolicy(SnapshotPolicyEdit)
    // Adds a forward, or replaces the one of its key in its place.
    case forward(PortForward)
    case unforward(PortForward.Key)
    case recording(RecordingSetting)
    case mute(Bool)
    case microphone(Bool)
    case camera(Bool)
    // The Mac's camera by its unique ID or name; nil follows the one macOS prefers.
    case cameraDevice(String?)
    case keepsMacAwake(Bool)
    case startsAtLogin(Bool)
    case watchdog(Bool)
    case rosetta(Bool)
    case acceleratedGraphics(Bool)
    // A Windows machine's displays on the engine, while it is stopped (ADR-0188).
    case displayCount(Int)
    // HDR from the machine's next start, as its EDID says it (ADR-0206).
    case highDynamicRange(Bool)
    case secureBoot(Bool)
    case securityKey(Bool)
    case nestedVirtualization(Bool)
    case egress(EgressEdit)
    case disc(DiscChange)
    // Adds a grant, or renews the credential's one in its place.
    case grantCredential(CredentialGrant)
    case revokeCredential(CredentialID)
    case endCredential(CredentialID, CredentialGrantEnd)

    public enum Timing: String, Codable, Hashable, Sendable {
        // The running machine's worker applies it first.
        case live
        // Refused while the machine runs.
        case whileStopped
        // Only recorded.
        case anyTime
    }

    public var timing: Timing {
        switch self {
        case .rename(_, let hostName):
            hostName == nil ? .anyTime : .whileStopped
        case .clipboard, .dragAndDrop, .appLaunchers, .share, .unshare, .shareReadOnly, .shortcuts, .forward,
            .unforward, .mute, .microphone, .camera, .cameraDevice, .keepsMacAwake, .egress, .disc:
            .live
        case .cpuCount, .memorySize, .network, .processorName, .rosetta, .acceleratedGraphics, .displayCount,
            .highDynamicRange, .secureBoot, .securityKey, .nestedVirtualization:
            .whileStopped
        case .snapshotPolicy, .recording, .startsAtLogin, .watchdog, .grantCredential, .revokeCredential,
            .endCredential:
            .anyTime
        }
    }

    // A machine with display ports connects and disconnects displays while it runs, as monitors plug in (ADR-0226).
    public func timing(for spec: VirtualMachineSpec, on macOS: HostMacOS = .everyFeature) -> Timing {
        if case .displayCount = self, spec.hasDisplayPorts(on: macOS) {
            return .live
        }
        return timing
    }

    // The credential a grant change is of; nil for every other change.
    public var credential: CredentialID? {
        switch self {
        case .grantCredential(let grant): grant.credential
        case .revokeCredential(let credential), .endCredential(let credential, _): credential
        default: nil
        }
    }

    // Against the machine as it is before the change; `limits` are the machine's on this Mac, for its hardware.
    public func validate(for spec: VirtualMachineSpec, limits: ResourceLimits? = nil) throws {
        switch self {
        case .rename(let name, let hostName):
            if let name { try MachineName.validate(name) }
            if let hostName { try HostName.validate(hostName) }
        case .clipboard(let sharing):
            try sharing.validate(for: spec.guestSystem)
        // Off is never refused, as on a Mac the bundle moved to.
        case .dragAndDrop(let on):
            guard !on || spec.guestSystem.map(DragAndDrop.takesFiles) != false else {
                throw DragAndDropError.notOnThisGuest(spec.guestSystem)
            }
        case .appLaunchers(let on):
            guard !on || AppLaunchers.takes(spec) else { throw AppLaunchersError.notOnThisMachine }
        case .share:
            guard spec.guestSystem?.hasGuestAgent != false else { throw NoGuestAgentError("Shared folders") }
            try SharedFolder.validate(applied(to: spec.shares ?? []))
        case .unshare(let name), .shareReadOnly(let name, _):
            guard (spec.shares ?? []).contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw SharedFolderError.noSuchShare(name)
            }
        case .shortcuts:
            try ShortcutProfile.validate(for: spec.system)
        case .cpuCount(let count):
            try limits?.check(cpuCount: count)
        case .memorySize(let size):
            try limits?.check(memorySize: size)
        case .network(let choice, let address, let interface):
            try choice.validate()
            if address != nil, choice.network == nil { throw FixedAddressRefusal.needsNamedNetwork }
            if let interface {
                guard let network = choice.network else { throw NetworkInterfaceRefusal.needsSharedNetwork }
                _ = try NetworkRecords().sending(network, through: interface.name)
            }
        case .processorName(let name):
            guard case .firmware(let boot) = spec.boot else { throw ProcessorModelError.notOnThisEngine }
            guard var processor = boot.processor else { throw VirtualMachineSpecError.noProcessor }
            processor.name = name
            try processor.validate()
        case .snapshotPolicy(let edit):
            try edit.validate()
        case .forward:
            guard spec.guestSystem?.hasGuestAgent != false else { throw NoGuestAgentError("Port forwards") }
            try PortForward.validate(applied(to: spec.forwards ?? []))
        case .unforward(let key):
            guard (spec.forwards ?? []).contains(where: { $0.key == key }) else {
                throw PortForwardError.noSuchForward(key, machine: spec.name)
            }
        case .watchdog(true):
            guard spec.guestSystem?.hasGuestAgent != false else { throw NoGuestAgentError("The watchdog's restarts") }
        case .recording, .keepsMacAwake, .startsAtLogin, .watchdog:
            break
        case .mute, .microphone:
            guard spec.takesSound else { throw SoundError.notOnThisMachine }
        case .camera, .cameraDevice:
            guard spec.takesCamera else { throw CameraError.notOnThisMachine }
            if case .cameraDevice(let device?) = self {
                try CameraSettings.validate(device: device)
            }
        case .rosetta:
            guard spec.takesRosetta else { throw RosettaError.notOnThisMachine }
        case .acceleratedGraphics(let on):
            guard spec.takesAcceleratedGraphics else { throw AcceleratedGraphicsError.notOnThisMachine }
            // Turning it off needs no check, as on a Mac the bundle moved to.
            if on, limits?.lacks(.acceleratedGraphics, on: spec) == true { throw AcceleratedGraphicsError.needsMacOS }
            if on, spec.guestSystem == .windows, let refusal = limits?.windowsAcceleratedGraphicsRefusal {
                throw refusal
            }
        case .displayCount(let count):
            // On Apple Virtualization a count takes 3D acceleration on a Mac that has it; on the engine one past what
            // Windows' driver draws stays for a clone that tries another (ADR-0188, ADR-0226).
            let macOS = limits?.macOS ?? .everyFeature
            guard spec.takesDisplayCount,
                count == 1 || spec.boot.engine == .hypervisor || spec.displayCountAvailability(on: macOS).isOffered
            else { throw DisplayError.countUnavailable(spec.oneDisplayReason(on: macOS)) }
            guard DisplaySpec.counts.contains(count) else { throw DisplayError.unsupportedCount(count) }
        case .highDynamicRange(let on):
            guard !on || spec.takesHighDynamicRange else { throw DisplayError.highDynamicRangeUnavailable }
        case .secureBoot(let on):
            guard case .uefi = spec.boot else { throw SecureBootError.notOnThisMachine }
            if on, limits?.lacks(.secureBoot, on: spec) == true { throw SecureBootError.needsMacOS }
        case .securityKey:
            guard spec.takesSecurityKey else { throw SecurityKeyError.notOnThisMachine }
        case .nestedVirtualization(let on):
            guard spec.takesNestedVirtualization else { throw NestedVirtualizationError.notOnMacOS }
            // Turning it off needs no check, as on a Mac the bundle moved to.
            if on, limits?.nestedVirtualization == false { throw NestedVirtualizationError.notOnThisMac }
        case .egress(let edit):
            if case .request(let request) = edit {
                try request.validate()
            }
            try edit.applied(to: spec.egress ?? .open).validate()
        case .disc(let change):
            let drives = spec.discDrives ?? []
            guard let index = change.index(among: drives) else { throw DiscDriveError.noSuchDrive(change.drive) }
            guard !drives[index].required else { throw DiscDriveError.required(change.drive) }
            if let disc = change.disc {
                try DiscDrive.check(disc)
            }
        case .grantCredential(let grant):
            try grant.validate()
        case .revokeCredential, .endCredential:
            break
        }
    }

    public func apply(to configuration: inout some ConfigurableMachine) {
        switch self {
        case .rename(let name, let hostName):
            if let name { configuration.name = name }
            if let hostName { configuration.hostName = hostName }
        case .clipboard(let sharing): configuration.clipboard = sharing
        case .dragAndDrop(let on): configuration.dragAndDrop = on ? nil : false
        case .appLaunchers(let on): configuration.appLaunchers = on ? nil : false
        case .share, .unshare, .shareReadOnly: configuration.shares = applied(to: configuration.shares)
        case .shortcuts(let profile): configuration.shortcuts = profile
        case .cpuCount(let count): configuration.cpuCount = count
        case .memorySize(let size): configuration.memorySize = size
        case .network(let choice, _, _): configuration.network = choice.attachment(keeping: configuration.network)
        case .processorName(let name): configuration.processor?.name = name
        case .snapshotPolicy(let edit): configuration.snapshotPolicy = edit.applied(to: configuration.snapshotPolicy)
        case .forward, .unforward: configuration.forwards = Self.recorded(applied(to: configuration.forwards ?? []))
        case .recording(let setting): configuration.recording = setting == .off ? nil : setting
        case .mute, .microphone: configuration.sound = applied(to: configuration.sound)
        case .camera, .cameraDevice: configuration.camera = Self.recorded(applied(to: configuration.camera))
        case .keepsMacAwake(let on): configuration.keepsMacAwake = on ? true : nil
        case .startsAtLogin(let on): configuration.startsAtLogin = on ? true : nil
        case .watchdog(let on): configuration.watchdog = on ? true : nil
        case .rosetta(let on): configuration.rosetta = on ? true : nil
        // Only a choice that differs from the system's default is written, so Windows machines without one have 3D.
        case .acceleratedGraphics(let on):
            let byDefault = configuration.operatingSystem.acceleratedGraphicsByDefault
            configuration.acceleratedGraphics = on == byDefault ? nil : on
        case .displayCount(let count): configuration.displayCount = count == 1 ? nil : count
        case .highDynamicRange(let on): configuration.highDynamicRange = on ? true : nil
        case .secureBoot(let on): configuration.secureBoot = on
        case .securityKey(let on): configuration.securityKey = on ? true : nil
        case .nestedVirtualization(let on): configuration.nestedVirtualization = on ? true : nil
        case .egress(let edit): configuration.egress = Self.recorded(edit.applied(to: configuration.egress ?? .open))
        // A library machine's one drive is drive 1.
        case .disc(let change): if change.drive == 1 { configuration.disc = change.disc }
        case .grantCredential, .revokeCredential, .endCredential:
            configuration.credentials = Self.recorded(applied(to: configuration.grants))
        }
    }

    // Granting again renews the grant in its place, with the placeholder the guest may hold; an end leaves a grant that
    // already ended as it was.
    public func applied(to grants: [CredentialGrant]) -> [CredentialGrant] {
        switch self {
        case .grantCredential(let grant):
            guard let index = grants.firstIndex(where: { $0.credential == grant.credential }) else {
                return grants + [grant]
            }
            var grants = grants
            grants[index] = grants[index].renewed(
                at: grant.grantedAt, expiry: grant.expiry, includesClones: grant.includesClones)
            return grants
        case .revokeCredential(let credential):
            return grants.filter { $0.credential != credential }
        case .endCredential(let credential, let end):
            return grants.map { grant in
                guard grant.credential == credential, grant.ended == nil else { return grant }
                var grant = grant
                grant.ended = end
                return grant
            }
        default:
            return grants
        }
    }

    // What a running machine's worker takes; the others never reach one.
    public func apply(to spec: inout VirtualMachineSpec) {
        switch self {
        // The title of its windows; Virtualization.framework's label keeps the name the run started with.
        case .rename(let name?, _): spec.name = name
        case .clipboard(let sharing): spec.clipboard = sharing
        case .dragAndDrop(let on): spec.dragAndDrop = on ? nil : false
        case .appLaunchers(let on): spec.appLaunchers = on ? nil : false
        case .share, .unshare, .shareReadOnly: spec.shares = applied(to: spec.shares ?? [])
        case .shortcuts(let profile): spec.shortcuts = profile
        case .forward, .unforward: spec.forwards = Self.recorded(applied(to: spec.forwards ?? []))
        case .mute, .microphone: spec.sound = applied(to: spec.sound)
        case .camera, .cameraDevice: spec.camera = applied(to: spec.camera)
        case .keepsMacAwake(let on): spec.keepsMacAwake = on ? true : nil
        case .egress(let edit): spec.egress = Self.recorded(edit.applied(to: spec.egress ?? .open))
        case .disc(let change):
            if let index = change.index(among: spec.discDrives ?? []) {
                spec.discDrives?[index].disc = change.disc
            }
        // A running machine with display ports takes it at once (ADR-0226).
        case .displayCount(let count): spec.displayCount = count == 1 ? nil : count
        case .rename, .cpuCount, .memorySize, .network, .processorName, .snapshotPolicy, .recording, .startsAtLogin,
            .watchdog, .rosetta, .acceleratedGraphics, .highDynamicRange, .secureBoot, .securityKey,
            .nestedVirtualization, .grantCredential, .revokeCredential, .endCredential:
            break
        }
    }

    // The share the change adds, replaces or flips, by its name.
    public var givenShare: String? {
        switch self {
        case .share(let share): share.name
        case .shareReadOnly(let name, _): name
        default: nil
        }
    }

    // A replaced forward keeps its place.
    public func applied(to forwards: [PortForward]) -> [PortForward] {
        switch self {
        case .forward(let forward): PortForward.adding(forward, to: forwards)
        case .unforward(let key): forwards.filter { $0.key != key }
        default: forwards
        }
    }

    // A machine without settings is quiet, so a change starts from there.
    public func applied(to sound: SoundSettings?) -> SoundSettings? {
        var settings = sound ?? .quiet
        switch self {
        case .mute(let on): settings.muted = on
        case .microphone(let on): settings.microphone = on
        default: return sound
        }
        return settings
    }

    // A machine without settings has its camera off, so a change starts from there.
    public func applied(to camera: CameraSettings?) -> CameraSettings? {
        var settings = camera ?? .off
        switch self {
        case .camera(let on): settings.on = on
        case .cameraDevice(let device): settings.device = device
        default: return camera
        }
        return settings
    }

    // Nor a camera that is off and follows macOS's choice, which is what absent means.
    private static func recorded(_ camera: CameraSettings?) -> CameraSettings? {
        camera == .off ? nil : camera
    }

    // config.json and the spec carry no empty list.
    private static func recorded(_ forwards: [PortForward]) -> [PortForward]? {
        forwards.isEmpty ? nil : forwards
    }

    private static func recorded(_ grants: [CredentialGrant]) -> [CredentialGrant]? {
        grants.isEmpty ? nil : grants
    }

    // Nor an open policy without rules, which is what absent means.
    private static func recorded(_ policy: EgressPolicy) -> EgressPolicy? {
        policy == .open ? nil : policy
    }

    // A replaced share keeps its place.
    public func applied(to shares: [SharedFolder]) -> [SharedFolder] {
        switch self {
        case .share(let share):
            var shares = shares
            if let index = shares.firstIndex(where: { $0.name.lowercased() == share.name.lowercased() }) {
                shares[index] = share
            } else {
                shares.append(share)
            }
            return shares
        case .unshare(let name):
            return shares.filter { $0.name.lowercased() != name.lowercased() }
        case .shareReadOnly(let name, let readOnly):
            return shares.map { share in
                guard share.name.lowercased() == name.lowercased() else { return share }
                var share = share
                share.readOnly = readOnly
                return share
            }
        default:
            return shares
        }
    }
}

extension MachineSettingChange: CustomStringConvertible {
    public var description: String {
        switch self {
        case .rename(let name, let hostName):
            [name.map { "name \"\($0)\"" }, hostName.map { "host name \($0)" }].compactMap(\.self).joined(
                separator: ", ")
        case .clipboard(let sharing): "clipboard \(sharing.rawValue)"
        case .dragAndDrop(let on): "drag and drop \(on ? "on" : "off")"
        case .appLaunchers(let on): "apps in Applications \(on ? "on" : "off")"
        case .share(let share):
            "share \(share.name) at \(share.folder.path(percentEncoded: false))" + (share.readOnly ? ", read-only" : "")
                + (share.events ? "" : ", without events")
        case .unshare(let name): "unshare \(name)"
        case .shareReadOnly(let name, let readOnly): "share \(name) \(readOnly ? "read-only" : "writable")"
        case .shortcuts(let profile): "shortcuts \(profile.rawValue)"
        case .cpuCount(let count): "\(count) processors"
        case .memorySize(let size): "\(ResourceLimitsError.size(size)) of memory"
        case .network(let choice, let address, let interface):
            "network \(choice)" + (address.map { " at \($0)" } ?? "") + (interface.map { " through \($0)" } ?? "")
        case .processorName(let name): "processor name \(name)"
        case .snapshotPolicy(let edit): "snapshot policy \(edit)"
        case .forward(let forward):
            "forward \(forward.transport.rawValue) \(forward.hostPort) to \(forward.guest.endpoint(forward.guestPort))"
        case .unforward(let key): "unforward \(key.transport.rawValue) \(key.hostPort)"
        case .recording(let setting): "recording \(setting.rawValue)"
        case .mute(let on): "mute \(on ? "on" : "off")"
        case .microphone(let on): "microphone \(on ? "on" : "off")"
        case .camera(let on): "camera \(on ? "on" : "off")"
        case .cameraDevice(let device): "camera \(device.map { "“\($0)”" } ?? "macOS's preferred")"
        case .keepsMacAwake(let on): "keep the Mac awake \(on ? "on" : "off")"
        case .startsAtLogin(let on): "start at login \(on ? "on" : "off")"
        case .watchdog(let on): "watchdog \(on ? "on" : "off")"
        case .rosetta(let on): "Rosetta \(on ? "on" : "off")"
        case .acceleratedGraphics(let on): "3D acceleration \(on ? "on" : "off")"
        case .displayCount(let count): count == 1 ? "1 display" : "\(count) displays"
        case .highDynamicRange(let on): "HDR \(on ? "on" : "off")"
        case .secureBoot(let on): "Secure Boot \(on ? "on" : "off")"
        case .securityKey(let on): "security key \(on ? "on" : "off")"
        case .nestedVirtualization(let on): "nested virtualization \(on ? "on" : "off")"
        case .egress(let edit): edit.description
        case .disc(let change): change.description
        case .grantCredential(let grant): "grant credential \(grant.credential) \(grant.expiry)"
        case .revokeCredential(let credential): "revoke credential \(credential)"
        case .endCredential(let credential, let end): "end credential \(credential): \(end.reason.rawValue)"
        }
    }
}

// A library machine's network: private NAT, or a shared or host-only network osmatesd keeps by name (ADR-0079,
// ADR-0148).
public enum NetworkChoice: Codable, Hashable, Sendable, CustomStringConvertible {
    case nat
    case shared(name: String)
    case hostOnly(name: String)

    public init(_ attachment: NetworkAttachment?) {
        switch attachment {
        case .vmnet(let network, _, _):
            self = network.mode == .hostOnly ? .hostOnly(name: network.name) : .shared(name: network.name)
        case .nat, nil: self = .nat
        }
    }

    // `nat`, `shared:<name>` or `host-only:<name>`, as `description` prints it.
    public init?(_ text: some StringProtocol) {
        if text == "nat" {
            self = .nat
            return
        }
        for mode in NetworkSpec.Mode.allCases {
            let prefix = "\(mode.label):"
            if text.hasPrefix(prefix), text.count > prefix.count {
                self = Self(mode, name: String(text.dropFirst(prefix.count)))
                return
            }
        }
        return nil
    }

    public init(_ mode: NetworkSpec.Mode, name: String) {
        self = mode == .hostOnly ? .hostOnly(name: name) : .shared(name: name)
    }

    // Nil on NAT.
    public var network: NetworkSpec? {
        switch self {
        case .nat: nil
        case .shared(let name): NetworkSpec(name: name)
        case .hostOnly(let name): NetworkSpec(name: name, mode: .hostOnly)
        }
    }

    public func validate() throws {
        try network?.validate()
    }

    // The machine keeps its MAC address, so its guest keeps its interface.
    public func attachment(keeping current: NetworkAttachment?) -> NetworkAttachment {
        let address = current?.macAddress ?? .randomLocallyAdministered()
        guard let network else { return .nat(macAddress: address) }
        return .vmnet(network: network, ownership: .daemon, macAddress: address)
    }

    public var description: String {
        network.map { "\($0.mode.label):\($0.name)" } ?? "nat"
    }
}

// A network that serves the Mac's own VPN names its interface, or it would follow that tunnel (ADR-0078).
public enum NetworkInterfaceChoice: Codable, Hashable, Sendable, CustomStringConvertible {
    case route
    case named(String)

    // `auto` or an interface's name, as `description` prints it.
    public init(_ text: String) {
        self = text == "auto" ? .route : .named(text)
    }

    // Nil follows the route.
    public var name: String? {
        if case .named(let name) = self { name } else { nil }
    }

    public var description: String {
        name ?? "auto"
    }
}

// What a setting change changes, in osmatesd's configuration and in the details a client shows before osmatesd answers.
public protocol ConfigurableMachine: ConfiguredMachine {
    var name: String { get set }
    var hostName: String { get set }
    var clipboard: ClipboardSharing { get set }
    var dragAndDrop: Bool? { get set }
    var appLaunchers: Bool? { get set }
    var shares: [SharedFolder] { get set }
    var shortcuts: ShortcutProfile? { get set }
    var cpuCount: Int { get set }
    var memorySize: UInt64 { get set }
    var network: NetworkAttachment? { get set }
    var display: DisplaySpec? { get set }
    var processor: ProcessorModel? { get set }
    var snapshotPolicy: SnapshotPolicy { get set }
    var forwards: [PortForward]? { get set }
    var recording: RecordingSetting? { get set }
    var sound: SoundSettings? { get set }
    var camera: CameraSettings? { get set }
    var keepsMacAwake: Bool? { get set }
    var startsAtLogin: Bool? { get set }
    var watchdog: Bool? { get set }
    var rosetta: Bool? { get set }
    var secureBoot: Bool? { get set }
    var securityKey: Bool? { get set }
    var acceleratedGraphics: Bool? { get set }
    var nestedVirtualization: Bool? { get set }
    var displayCount: Int? { get set }
    var highDynamicRange: Bool? { get set }
    var egress: EgressPolicy? { get set }
    var disc: URL? { get set }
    var credentials: [CredentialGrant]? { get set }
}

extension MachineConfiguration: ConfigurableMachine {}
extension MachineDetails: ConfigurableMachine {}

extension ConfigurableMachine {
    // More displays than the guest's display driver draws: it draws display 0 alone, which loses its EDID's modes
    // (ADR-0188).
    public var guestDrawsOneDisplay: Bool {
        engine == .hypervisor && display != nil && (displayCount ?? 1) > 1
            && !operatingSystem.displayDriverDrawsEveryScanout
    }

    // HDR the guest's display driver does not draw: the window shows its 8-bit picture as before (ADR-0206).
    public var guestDrawsNoHighDynamicRange: Bool {
        highDynamicRange == true && takesHighDynamicRange && !operatingSystem.displayDriverDrawsHighDynamicRange
    }
}

// Which machines' apps get launchers in Applications, each its own app on the Mac (ADR-0249 points 1 and 15).
public enum AppLaunchers {
    public static func takes(system: GuestOperatingSystem?, engine: VirtualMachineEngineKind, hasDisplay: Bool) -> Bool
    {
        system == .windows && engine == .hypervisor && hasDisplay
    }

    public static func takes(_ spec: VirtualMachineSpec) -> Bool {
        takes(system: spec.guestSystem, engine: spec.boot.engine, hasDisplay: spec.display != nil)
    }
}

public enum AppLaunchersError: Error, Hashable, Sendable, CustomStringConvertible {
    case notOnThisMachine

    public var description: String {
        "Only Windows machines on the OSMates engine show their apps in Mac windows of their own."
    }
}

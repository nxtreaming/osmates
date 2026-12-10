import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What a machine's Settings window searches: a setting, or a section of them, in its pane's order. Each shows only for
// the machines whose pane draws it, as `isShown(by:screen:)` says (ADR-0219).
public enum MachineSettingsItem: String, SettingsIndexEntry {
    case name, hostName, reach
    case processors, memory, engine, processorName, firmware, rosetta, secureBoot, nestedVirtualization
    case disk
    case displaySize, retina, displayCount, highDynamicRange, acceleratedGraphics, appLaunchers
    case mute, microphone
    case keepMacAwake, startAtLogin, watchdog
    case connection, networkAccess, packageRegistries, gitHub, modelAPIs, allowedDestinations, identity, portForwards
    case clipboard, dragAndDrop, sharedFolders
    case camera, macCamera, securityKey
    case usbDevices
    case snapshotsBeforeReverting, snapshotSchedule, snapshotsIncludeMemory, snapshotsKeep
    case recording, guestRequests, permissions, credentials

    // The switch of a preset in Allowed Destinations Only.
    public init(_ preset: EgressPreset) {
        self =
            switch preset {
            case .packages: .packageRegistries
            case .github: .gitHub
            case .models: .modelAPIs
            }
    }

    public var pane: MachineSettingsPane {
        switch self {
        case .name, .hostName, .reach: .general
        case .processors, .memory, .engine, .processorName, .firmware, .rosetta, .secureBoot, .nestedVirtualization:
            .hardware
        case .disk: .storage
        case .displaySize, .retina, .displayCount, .highDynamicRange, .acceleratedGraphics, .appLaunchers: .display
        case .mute, .microphone: .sound
        case .keepMacAwake, .startAtLogin, .watchdog: .power
        case .connection, .networkAccess, .packageRegistries, .gitHub, .modelAPIs, .allowedDestinations, .identity,
            .portForwards:
            .network
        case .clipboard, .dragAndDrop, .sharedFolders: .sharing
        case .camera, .macCamera, .securityKey: .devices
        case .usbDevices: .usb
        case .snapshotsBeforeReverting, .snapshotSchedule, .snapshotsIncludeMemory, .snapshotsKeep: .snapshots
        case .recording, .guestRequests, .permissions, .credentials: .agents
        }
    }

    public var kind: SettingsEntryKind {
        switch self {
        case .reach, .engine, .firmware, .disk, .identity, .portForwards, .sharedFolders, .usbDevices, .permissions,
            .credentials:
            .section
        default: .row
        }
    }

    // The label the pane shows, but for Allowed Destinations, whose table has none.
    public var title: LocalizedStringResource {
        switch self {
        case .name: LocalizedStringResource("Name", bundle: Self.bundle)
        case .hostName: LocalizedStringResource("Host Name", bundle: Self.bundle)
        case .reach: LocalizedStringResource("What It Reaches", bundle: Self.bundle)
        case .processors: LocalizedStringResource("CPUs", bundle: Self.bundle)
        case .memory: LocalizedStringResource("Memory", bundle: Self.bundle)
        case .engine: LocalizedStringResource("Engine", bundle: Self.bundle)
        case .processorName: LocalizedStringResource("Processor Name", bundle: Self.bundle)
        case .firmware: LocalizedStringResource("Firmware", bundle: Self.bundle)
        case .rosetta: LocalizedStringResource("Run x86_64 Programs with Rosetta", bundle: Self.bundle)
        case .secureBoot: LocalizedStringResource("Secure Boot", bundle: Self.bundle)
        case .nestedVirtualization: LocalizedStringResource("Nested Virtualization", bundle: Self.bundle)
        case .disk: LocalizedStringResource("Disk", bundle: Self.bundle)
        case .displaySize: LocalizedStringResource("Size", bundle: Self.bundle)
        case .retina: LocalizedStringResource("Retina", bundle: Self.bundle)
        case .displayCount: LocalizedStringResource("Displays", bundle: Self.bundle)
        case .highDynamicRange: LocalizedStringResource("High Dynamic Range", bundle: Self.bundle)
        case .acceleratedGraphics: LocalizedStringResource("3D Acceleration", bundle: Self.bundle)
        case .appLaunchers: LocalizedStringResource("Add Apps to the Applications Folder", bundle: Self.bundle)
        case .mute: LocalizedStringResource("Mute", bundle: Self.bundle)
        case .microphone: LocalizedStringResource("Microphone", bundle: Self.bundle)
        case .keepMacAwake: LocalizedStringResource("Keep This Mac Awake While It Runs", bundle: Self.bundle)
        case .startAtLogin: LocalizedStringResource("Start at Login", bundle: Self.bundle)
        case .watchdog: LocalizedStringResource("Restart When Not Responding", bundle: Self.bundle)
        case .connection: LocalizedStringResource("Connection", bundle: Self.bundle)
        case .networkAccess: LocalizedStringResource("Network Access", bundle: Self.bundle)
        case .packageRegistries: LocalizedStringResource("Package Registries", bundle: Self.bundle)
        case .gitHub: LocalizedStringResource("GitHub", bundle: Self.bundle)
        case .modelAPIs: LocalizedStringResource("Model APIs", bundle: Self.bundle)
        case .allowedDestinations: LocalizedStringResource("Allowed Destinations", bundle: Self.bundle)
        case .identity: LocalizedStringResource("Identity", bundle: Self.bundle)
        case .portForwards: LocalizedStringResource("Port Forwards", bundle: Self.bundle)
        case .clipboard: LocalizedStringResource("Clipboard", bundle: Self.bundle)
        case .dragAndDrop: LocalizedStringResource("Drag and Drop", bundle: Self.bundle)
        case .sharedFolders: LocalizedStringResource("Shared Folders", bundle: Self.bundle)
        case .camera: LocalizedStringResource("Camera", bundle: Self.bundle)
        case .macCamera: LocalizedStringResource("Mac Camera", bundle: Self.bundle)
        case .securityKey: LocalizedStringResource("Security Key", bundle: Self.bundle)
        case .usbDevices: LocalizedStringResource("Devices Given to OSMates", bundle: Self.bundle)
        case .snapshotsBeforeReverting: LocalizedStringResource("Before Reverting", bundle: Self.bundle)
        case .snapshotSchedule: LocalizedStringResource("While Running", bundle: Self.bundle)
        case .snapshotsIncludeMemory: LocalizedStringResource("Include Memory", bundle: Self.bundle)
        case .snapshotsKeep: LocalizedStringResource("Keep", bundle: Self.bundle)
        case .recording: LocalizedStringResource("Record Agent Sessions", bundle: Self.bundle)
        case .guestRequests:
            LocalizedStringResource(
                "Programs in This Machine May Ask for Snapshots, Reverts and Restarts", bundle: Self.bundle)
        case .permissions: LocalizedStringResource("Permissions", bundle: Self.bundle)
        case .credentials: LocalizedStringResource("Credentials", bundle: Self.bundle)
        }
    }

    // Plural where people may type either form: a word is found by its beginning.
    public var keywords: [LocalizedStringResource] {
        switch self {
        case .name:
            [
                LocalizedStringResource("rename", bundle: Self.bundle),
                LocalizedStringResource("title", bundle: Self.bundle),
                LocalizedStringResource("label", bundle: Self.bundle),
            ]
        case .hostName:
            [
                LocalizedStringResource("hostname", bundle: Self.bundle),
                LocalizedStringResource("ssh", bundle: Self.bundle),
                LocalizedStringResource("network name", bundle: Self.bundle),
                LocalizedStringResource("computer name", bundle: Self.bundle),
                LocalizedStringResource("dns", bundle: Self.bundle),
            ]
        case .processors:
            [
                LocalizedStringResource("processors", bundle: Self.bundle),
                LocalizedStringResource("cores", bundle: Self.bundle),
            ]
        case .reach:
            [
                LocalizedStringResource("isolate", bundle: Self.bundle),
                LocalizedStringResource("boundary", bundle: Self.bundle),
                LocalizedStringResource("access", bundle: Self.bundle),
                LocalizedStringResource("sandbox", bundle: Self.bundle),
                LocalizedStringResource("security", bundle: Self.bundle),
            ]
        case .memory: [LocalizedStringResource("RAM", bundle: Self.bundle)]
        case .engine:
            [
                LocalizedStringResource("Apple Virtualization", bundle: Self.bundle),
                LocalizedStringResource("OSMates engine", bundle: Self.bundle),
                LocalizedStringResource("hypervisor", bundle: Self.bundle),
            ]
        case .processorName:
            [
                LocalizedStringResource("CPU name", bundle: Self.bundle),
                LocalizedStringResource("model", bundle: Self.bundle),
            ]
        case .firmware:
            [
                LocalizedStringResource("UEFI", bundle: Self.bundle),
                LocalizedStringResource("EDK2", bundle: Self.bundle),
                LocalizedStringResource("BitLocker", bundle: Self.bundle),
                LocalizedStringResource("update firmware", bundle: Self.bundle),
            ]
        case .rosetta:
            [
                LocalizedStringResource("Intel", bundle: Self.bundle),
                LocalizedStringResource("x86", bundle: Self.bundle),
                LocalizedStringResource("amd64", bundle: Self.bundle),
            ]
        case .secureBoot:
            [
                LocalizedStringResource("shim", bundle: Self.bundle),
                LocalizedStringResource("signed", bundle: Self.bundle),
                LocalizedStringResource("boot loader", bundle: Self.bundle),
                LocalizedStringResource("kernel modules", bundle: Self.bundle),
            ]
        case .nestedVirtualization:
            [
                LocalizedStringResource("hypervisor", bundle: Self.bundle),
                LocalizedStringResource("KVM", bundle: Self.bundle),
                LocalizedStringResource("WSL", bundle: Self.bundle),
                LocalizedStringResource("Hyper-V", bundle: Self.bundle),
            ]
        case .disk:
            [
                LocalizedStringResource("size", bundle: Self.bundle),
                LocalizedStringResource("grow", bundle: Self.bundle),
                LocalizedStringResource("resize", bundle: Self.bundle),
                LocalizedStringResource("space", bundle: Self.bundle),
                LocalizedStringResource("system volume", bundle: Self.bundle),
            ]
        case .displaySize:
            [
                LocalizedStringResource("resolution", bundle: Self.bundle),
                LocalizedStringResource("Custom", bundle: Self.bundle),
                LocalizedStringResource("This Mac’s Screen", bundle: Self.bundle),
                LocalizedStringResource("pixels", bundle: Self.bundle),
                LocalizedStringResource("width", bundle: Self.bundle),
                LocalizedStringResource("height", bundle: Self.bundle),
            ]
        case .retina:
            [
                LocalizedStringResource("scale", bundle: Self.bundle),
                LocalizedStringResource("HiDPI", bundle: Self.bundle),
            ]
        case .displayCount:
            [
                LocalizedStringResource("monitors", bundle: Self.bundle),
                LocalizedStringResource("screens", bundle: Self.bundle),
            ]
        case .appLaunchers:
            [
                LocalizedStringResource("Dock", bundle: Self.bundle),
                LocalizedStringResource("Launchpad", bundle: Self.bundle),
                LocalizedStringResource("Spotlight", bundle: Self.bundle),
                LocalizedStringResource("windows", bundle: Self.bundle),
            ]
        case .highDynamicRange:
            [
                LocalizedStringResource("HDR", bundle: Self.bundle),
                LocalizedStringResource("EDR", bundle: Self.bundle),
                LocalizedStringResource("brightness", bundle: Self.bundle),
            ]
        case .acceleratedGraphics:
            [
                LocalizedStringResource("GPU", bundle: Self.bundle),
                LocalizedStringResource("OpenGL", bundle: Self.bundle),
                LocalizedStringResource("graphics", bundle: Self.bundle),
            ]
        case .mute:
            [
                LocalizedStringResource("speakers", bundle: Self.bundle),
                LocalizedStringResource("audio", bundle: Self.bundle),
                LocalizedStringResource("output", bundle: Self.bundle),
                LocalizedStringResource("volume", bundle: Self.bundle),
            ]
        case .microphone:
            [
                LocalizedStringResource("input", bundle: Self.bundle),
                LocalizedStringResource("record", bundle: Self.bundle),
                LocalizedStringResource("mic", bundle: Self.bundle),
            ]
        case .keepMacAwake:
            [
                LocalizedStringResource("sleep", bundle: Self.bundle),
                LocalizedStringResource("awake", bundle: Self.bundle),
                LocalizedStringResource("lid", bundle: Self.bundle),
                LocalizedStringResource("energy", bundle: Self.bundle),
            ]
        case .startAtLogin:
            [
                LocalizedStringResource("login", bundle: Self.bundle),
                LocalizedStringResource("launch", bundle: Self.bundle),
                LocalizedStringResource("automatically", bundle: Self.bundle),
                LocalizedStringResource("restart", bundle: Self.bundle),
            ]
        case .watchdog:
            [
                LocalizedStringResource("watchdog", bundle: Self.bundle),
                LocalizedStringResource("hangs", bundle: Self.bundle),
                LocalizedStringResource("frozen", bundle: Self.bundle),
                LocalizedStringResource("unresponsive", bundle: Self.bundle),
            ]
        case .connection:
            [
                LocalizedStringResource("NAT", bundle: Self.bundle),
                LocalizedStringResource("Shared Network", bundle: Self.bundle),
                LocalizedStringResource("Host-Only Network", bundle: Self.bundle),
                LocalizedStringResource("network name", bundle: Self.bundle),
                LocalizedStringResource("New Network", bundle: Self.bundle),
            ]
        case .networkAccess:
            [
                LocalizedStringResource("egress", bundle: Self.bundle),
                LocalizedStringResource("firewall", bundle: Self.bundle),
                LocalizedStringResource("internet", bundle: Self.bundle),
                LocalizedStringResource("Allowed Destinations Only", bundle: Self.bundle),
                LocalizedStringResource("Blocked", bundle: Self.bundle),
                LocalizedStringResource("Open", bundle: Self.bundle),
                LocalizedStringResource("GitHub", bundle: Self.bundle),
                LocalizedStringResource("packages", bundle: Self.bundle),
                LocalizedStringResource("model APIs", bundle: Self.bundle),
            ]
        case .packageRegistries, .gitHub, .modelAPIs: []
        case .allowedDestinations:
            [
                LocalizedStringResource("destinations", bundle: Self.bundle),
                LocalizedStringResource("rules", bundle: Self.bundle),
                LocalizedStringResource("hosts", bundle: Self.bundle),
                LocalizedStringResource("domains", bundle: Self.bundle),
                LocalizedStringResource("ports", bundle: Self.bundle),
            ]
        case .identity:
            [
                LocalizedStringResource("MAC address", bundle: Self.bundle),
                LocalizedStringResource("IP address", bundle: Self.bundle),
                LocalizedStringResource("addresses", bundle: Self.bundle),
            ]
        case .portForwards:
            [
                LocalizedStringResource("forwards", bundle: Self.bundle),
                LocalizedStringResource("ports", bundle: Self.bundle),
                LocalizedStringResource("localhost", bundle: Self.bundle),
            ]
        case .clipboard:
            [
                LocalizedStringResource("copy", bundle: Self.bundle),
                LocalizedStringResource("paste", bundle: Self.bundle),
                LocalizedStringResource("Mac to Machine", bundle: Self.bundle),
                LocalizedStringResource("Machine to Mac", bundle: Self.bundle),
                LocalizedStringResource("Both Ways", bundle: Self.bundle),
            ]
        case .dragAndDrop:
            [
                LocalizedStringResource("drop", bundle: Self.bundle),
                LocalizedStringResource("files", bundle: Self.bundle),
                LocalizedStringResource("Finder", bundle: Self.bundle),
            ]
        case .sharedFolders:
            [
                LocalizedStringResource("shares", bundle: Self.bundle),
                LocalizedStringResource("folders", bundle: Self.bundle),
                LocalizedStringResource("files", bundle: Self.bundle),
                LocalizedStringResource("Read Only", bundle: Self.bundle),
            ]
        case .camera:
            [
                LocalizedStringResource("webcam", bundle: Self.bundle),
                LocalizedStringResource("video", bundle: Self.bundle),
            ]
        case .macCamera:
            [
                LocalizedStringResource("camera", bundle: Self.bundle),
                LocalizedStringResource("Preferred by macOS", bundle: Self.bundle),
            ]
        case .securityKey:
            [
                LocalizedStringResource("FIDO2", bundle: Self.bundle),
                LocalizedStringResource("passkeys", bundle: Self.bundle),
                LocalizedStringResource("WebAuthn", bundle: Self.bundle),
                LocalizedStringResource("Touch ID", bundle: Self.bundle),
            ]
        case .usbDevices:
            [
                LocalizedStringResource("USB", bundle: Self.bundle),
                LocalizedStringResource("attach", bundle: Self.bundle),
                LocalizedStringResource("detach", bundle: Self.bundle),
                LocalizedStringResource("Virtual Machine Accessories", bundle: Self.bundle),
                LocalizedStringResource("remembered", bundle: Self.bundle),
                LocalizedStringResource("forget", bundle: Self.bundle),
            ]
        case .snapshotsBeforeReverting:
            [
                LocalizedStringResource("automatic snapshots", bundle: Self.bundle),
                LocalizedStringResource("revert", bundle: Self.bundle),
            ]
        case .snapshotSchedule:
            [
                LocalizedStringResource("automatic snapshots", bundle: Self.bundle),
                LocalizedStringResource("schedule", bundle: Self.bundle),
                LocalizedStringResource("Every Hour", bundle: Self.bundle),
                LocalizedStringResource("Every Day", bundle: Self.bundle),
            ]
        case .snapshotsIncludeMemory:
            [
                LocalizedStringResource("automatic snapshots", bundle: Self.bundle),
                LocalizedStringResource("memory", bundle: Self.bundle),
            ]
        case .snapshotsKeep:
            [
                LocalizedStringResource("automatic snapshots", bundle: Self.bundle),
                LocalizedStringResource("keep", bundle: Self.bundle),
                LocalizedStringResource("delete", bundle: Self.bundle),
            ]
        case .recording:
            [
                LocalizedStringResource("recordings", bundle: Self.bundle),
                LocalizedStringResource("screenshots", bundle: Self.bundle),
                LocalizedStringResource("video", bundle: Self.bundle),
                LocalizedStringResource("trajectory", bundle: Self.bundle),
            ]
        case .guestRequests:
            [
                LocalizedStringResource("osmates-agent host", bundle: Self.bundle),
                LocalizedStringResource("guest", bundle: Self.bundle),
                LocalizedStringResource("revert", bundle: Self.bundle),
                LocalizedStringResource("restart", bundle: Self.bundle),
            ]
        case .permissions:
            [
                LocalizedStringResource("Allow an Agent", bundle: Self.bundle),
                LocalizedStringResource("access", bundle: Self.bundle),
                LocalizedStringResource("grants", bundle: Self.bundle),
            ]
        case .credentials:
            [
                LocalizedStringResource("tokens", bundle: Self.bundle),
                LocalizedStringResource("secrets", bundle: Self.bundle),
                LocalizedStringResource("API keys", bundle: Self.bundle),
                LocalizedStringResource("placeholder", bundle: Self.bundle),
                LocalizedStringResource("grant", bundle: Self.bundle),
                LocalizedStringResource("revoke", bundle: Self.bundle),
                LocalizedStringResource("authority", bundle: Self.bundle),
            ]
        }
    }

    // Whether the pane draws it for this machine, on this screen; the index test holds the two in step.
    @MainActor
    public func isShown(by model: MachineSettingsModel, screen: MachineSettingsHost.Screen?) -> Bool {
        let display = model.configuration?.display != nil
        return switch self {
        case .name, .hostName, .processors, .memory, .engine, .disk, .keepMacAwake, .startAtLogin, .watchdog,
            .connection,
            .networkAccess, .identity, .portForwards, .sharedFolders, .usbDevices, .snapshotsBeforeReverting,
            .snapshotSchedule, .snapshotsIncludeMemory, .snapshotsKeep, .recording, .permissions:
            true
        case .processorName: model.processorName != nil
        case .firmware: model.firmware.isOffered
        case .rosetta: model.hasRosetta
        case .secureBoot: model.hasSecureBoot
        case .nestedVirtualization: model.offersNestedVirtualization
        case .displaySize: display
        case .retina: display && model.offersRetina
        case .displayCount: display && (model.offersDisplayCount || model.oneDisplayReason != nil)
        case .highDynamicRange:
            display && model.offersHighDynamicRange(screenShowsExtendedRange: screen?.showsExtendedRange == true)
        case .acceleratedGraphics: display && model.hasAcceleratedGraphics
        case .appLaunchers: display && model.offersAppLaunchers
        case .mute, .microphone: model.hasSound
        case .packageRegistries, .gitHub, .modelAPIs, .allowedDestinations: model.egress.policy.mode == .allowlist
        case .clipboard: model.offersClipboard && model.configuration != nil
        case .dragAndDrop: model.offersDragAndDrop
        case .reach: model.reach != nil
        case .camera, .macCamera: model.hasCamera
        case .securityKey: model.hasSecurityKey
        case .guestRequests: model.offersGuestRequests && model.agents != nil
        case .credentials: model.credentials != nil && model.configuration?.isTemplate == false
        }
    }

    // What the machine's window finds: the entries it shows, so "rosetta" finds nothing on Windows, and each preset by
    // the hosts its switch lists under its name.
    @MainActor
    static func search(
        of model: MachineSettingsModel, screen: MachineSettingsHost.Screen?, locale: Locale = .current
    ) -> SettingsSearch<MachineSettingsItem> {
        SettingsSearch(
            entries: allCases.filter { $0.pane.isShown(by: model) && $0.isShown(by: model, screen: screen) },
            extraWords: Dictionary(uniqueKeysWithValues: EgressPreset.allCases.map { (Self($0), [$0.summary]) }),
            locale: locale)
    }

    private static var bundle: LocalizedStringResource.BundleDescription {
        .atURL(Bundle.module.bundleURL)
    }
}

extension MachineSettingsPane: SettingsIndexPane {
    public var title: String {
        switch self {
        case .general: String(localized: "General", bundle: .module)
        case .hardware: String(localized: "Hardware", bundle: .module)
        case .storage: String(localized: "Storage", bundle: .module)
        case .display: String(localized: "Display", bundle: .module)
        case .sound: String(localized: "Sound", bundle: .module)
        case .power: String(localized: "Power", bundle: .module)
        case .network: String(localized: "Network", bundle: .module)
        case .sharing: String(localized: "Sharing", bundle: .module)
        case .devices: String(localized: "Devices", bundle: .module)
        case .usb: String(localized: "USB", bundle: .module)
        case .snapshots: String(localized: "Snapshots", bundle: .module)
        case .agents: String(localized: "Agents", bundle: .module)
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .hardware: "cpu"
        case .storage: "internaldrive"
        case .display: "display"
        case .sound: "speaker.wave.2"
        case .power: "powersleep"
        case .network: "network"
        case .sharing: "folder"
        case .devices: "key.horizontal"
        case .usb: "cable.connector"
        case .snapshots: "clock.arrow.circlepath"
        case .agents: "person.badge.key"
        }
    }

    // A pane shows when the machine has what it holds; a link or the memory that names another opens General, which
    // every machine shows (ADR-0235).
    @MainActor
    public func isShown(by model: MachineSettingsModel) -> Bool {
        switch self {
        case .display: model.configuration?.display != nil
        case .sound: model.hasSound
        case .devices: model.hasCamera || model.hasSecurityKey
        case .general, .hardware, .storage, .power, .network, .sharing, .usb, .snapshots, .agents: true
        }
    }
}

extension View {
    public func settingsItem(_ item: MachineSettingsItem) -> some View {
        settingsEntry(item)
    }

    public func settingsItem(member item: MachineSettingsItem) -> some View {
        settingsEntry(member: item)
    }
}

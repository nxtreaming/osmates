import Foundation
import OSMatesDomain

// What a machine's worker tells osmatesd of the guest's apps and asks of their launchers (ADR-0249 points 12 and 13).
public protocol LauncherCatalog: Sendable {
    // The apps of the guest's list as it is now; osmatesd answers the icons it has no pixels for, and the apps that
    // have a launcher.
    func launcherApps(_ apps: [GuestApp], digest: String, of machine: VirtualMachineID) async throws
        -> LauncherIconsWanted
    // An icon's 256 by 256 premultiplied BGRA pixels, whose SHA-256 is `icon`.
    func launcherIcon(_ icon: String, pixels: Data, of machine: VirtualMachineID) async throws
    // Opens the app's launcher without activating it; refused when the app has none.
    func openLauncher(of app: String, on machine: VirtualMachineID) async throws
}

public struct LauncherIconsWanted: Codable, Hashable, Sendable {
    public var wanted: [String]
    // The ids of the apps that have a launcher now.
    public var launchers: [String]

    public init(wanted: [String], launchers: [String]) {
        self.wanted = wanted
        self.launchers = launchers
    }
}

// What follows a machine's launchers in osmatesd: its name, its deletion and its setting (ADR-0249 point 12).
public protocol MachineLaunchers: Sendable {
    func machineRenamed(_ machine: VirtualMachineID, from old: String, to new: String) async
    func machineDeleted(_ machine: VirtualMachineID, name: String) async
    func launchersTurnedOff(_ machine: VirtualMachineID, name: String) async
}

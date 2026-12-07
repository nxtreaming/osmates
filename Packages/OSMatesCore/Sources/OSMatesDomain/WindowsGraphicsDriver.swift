import Foundation

// The Microsoft-signed Windows 3D driver package the app carries as its release published it, a zip pinned by SHA-256
// whose files are never changed, as any change breaks the catalog's signature. Each boot of a Windows machine with a
// virtio GPU checks it: the accelerated GPU drives with it, and a start on the 2D GPU removes it, as it binds that GPU
// too and fails there (ADR-0193).
public struct WindowsGraphicsDriver: Hashable, Sendable {
    public var name: String
    public var file: WindowsDriverFile
    // Where the zip keeps the INF.
    public var setupFolder: String
    public var setupFile: String
    // The INF's DriverVer version, which Windows gives for each device the package drives: this package's first, then
    // those of packages an earlier release carried, which a start on the 2D GPU removes too.
    public var versions: [String]
    // The INF's SHA-256 in each of those packages, as Windows publishes it unchanged in C:\Windows\INF.
    public var setupFileDigests: [String]

    public init(
        name: String, file: WindowsDriverFile, setupFolder: String, setupFile: String, versions: [String],
        setupFileDigests: [String]
    ) {
        self.name = name
        self.file = file
        self.setupFolder = setupFolder
        self.setupFile = setupFile
        self.versions = versions
        self.setupFileDigests = setupFileDigests
    }

    public static let current = WindowsGraphicsDriver(
        name: "viogpu3d 0.6",
        file: WindowsDriverFile(
            folder: "viogpu3d", name: "viogpu3d-arm64x-signed.zip",
            sha256: "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f"),
        setupFolder: "drivers\\viogpu3d", setupFile: "viogpu3d.inf", versions: ["100.6.101.58000"],
        setupFileDigests: ["b5b05426e733c81f3991c195be01423f72ad80fac97cdde9b5d2e6198c8602c2"])

    // Both virtio GPUs have it among their compatible IDs, and so does every package that drives either.
    public static let gpuID = "PCI\\VEN_1AF4&DEV_1050"
    // The accelerated GPU's own hardware ID, by its revision (ADR-0057's amendment of 2026-11-14).
    public static let acceleratedGPUID = "PCI\\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02"

    // The package writes TdrDebugMode 1, which turns off Windows' GPU timeout detection for every adapter; without the
    // value Windows resets a GPU that stops answering, which is its default.
    public static let graphicsDriversKey = "HKLM\\SYSTEM\\CurrentControlSet\\Control\\GraphicsDrivers"
    public static let timeoutDetectionValue = "TdrDebugMode"

    // Only administrators, SYSTEM and TrustedInstaller write there, as for the driver set (ADR-0114).
    public var stagingFolder: String { "\(WindowsDriverSet.stagingParent)\\\(file.folder)" }
    public var stagedFile: String { "\(stagingFolder)\\\(file.name)" }
    public var stagedSetupFile: String { "\(stagingFolder)\\\(setupFolder)\\\(setupFile)" }

    public static func publishedSetupFile(_ inf: String) -> String { "C:\\Windows\\INF\\\(inf)" }

    public func step(for gpu: VirtioGPUKind, devices: [GuestDeviceDriver]) -> WindowsGraphicsDriverStep {
        let ours = devices.filter { device in device.version.map(versions.contains) == true }
        switch gpu {
        case .accelerated:
            let prefix = Self.acceleratedGPUID.lowercased() + "\\"
            guard let gpu = devices.first(where: { $0.present && $0.instance.lowercased().hasPrefix(prefix) }) else {
                return .none
            }
            if gpu.version == versions.first { return .keep }
            let older = ours.filter { $0.version != versions.first }.compactMap(\.inf)
            return .install(replacing: Array(Set(older)).sorted())
        case .standard:
            let installed = Array(Set(ours.compactMap(\.inf))).sorted()
            return installed.isEmpty ? .none : .remove(installed)
        }
    }
}

// The virtio GPU a run of a machine on the engine has, which the engine decides as it starts (ADR-0193).
public enum VirtioGPUKind: String, Codable, Hashable, Sendable {
    case standard
    // A Windows guest gets it only with the Direct3D capability set.
    case accelerated
}

public enum WindowsGraphicsDriverStep: Hashable, Sendable {
    // Nothing to drive, or nothing of the package's to take away.
    case none
    // The accelerated GPU drives with this package; TdrDebugMode goes back to Windows' default.
    case keep
    // On the accelerated GPU alone, then TdrDebugMode as for `keep`; the published INFs of an older package go after.
    case install(replacing: [String])
    // Each published INF of a package of ours, from every device it drives and from the driver store.
    case remove([String])
}

// A device instance, present or not, as Windows' device properties give it: its driver's published INF, such as
// oem4.inf, and DriverVer's version; a present device's problem code when it has one (ADR-0193).
public struct GuestDeviceDriver: Codable, Hashable, Sendable {
    public var instance: String
    public var present: Bool
    public var inf: String?
    public var version: String?
    public var problem: UInt32?

    public init(instance: String, present: Bool, inf: String? = nil, version: String? = nil, problem: UInt32? = nil) {
        self.instance = instance
        self.present = present
        self.inf = inf
        self.version = version
        self.problem = problem
    }

    public static let instanceLength = 200
    public static let mostDevices = 64

    // The words a device's fields may hold: an instance of PCI's form, an INF's file name and a version of up to four
    // numbers; anything else is the guest's mistake.
    public var violation: String? {
        guard !instance.isEmpty, instance.utf8.count <= Self.instanceLength,
            instance.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else { return "a device instance of \(instance.utf8.count) bytes or with other characters" }
        if let inf, !Self.isFileName(inf) { return "a driver INF that is no file name" }
        if let version, !Self.isVersion(version) { return "a driver version that is no version" }
        if let problem, problem > 0xFF { return "problem code \(problem)" }
        if problem != nil, !present { return "a problem code for a device that is not present" }
        return nil
    }

    static let fileNameCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.")

    static func isFileName(_ name: String) -> Bool {
        (5...64).contains(name.count) && name.lowercased().hasSuffix(".inf")
            && name.allSatisfy(fileNameCharacters.contains)
    }

    // Each of DriverVer's numbers is a 16-bit one.
    static func isVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        return (1...4).contains(parts.count)
            && parts.allSatisfy { part in
                (1...5).contains(part.utf8.count) && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
                    && UInt16(part) != nil
            }
    }
}

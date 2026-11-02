import Foundation
import OSMatesDomain

// A machine bundle's config.plist, read for the identity, the resources and the disks (ADR-0117). A value of the wrong
// type counts as absent; `-uuid` or `-smbios ...uuid=` among the extra arguments makes the UUID unknown, as QEMU then
// takes that one. A bundle whose Backend is Apple also gives its boot system, its Mac platform's data and auxiliary
// storage, and its drives' NVMe and read-only flags (ADR-0147 point 4).
struct MachinePlist: Equatable {
    struct Drive: Equatable {
        // Nil for a drive outside the bundle.
        var imageName: String?
        var isDisk: Bool
        var controller: ImportController?
    }

    static let fileName = "config.plist"
    static let largestFile = 1 << 20
    static let mostDrives = 64
    static let appleBackend = "Apple"

    var name: String?
    var systemUUID: UUID?
    var uuidOverridden: Bool
    var cpuCount: Int?
    var memorySize: UInt64?
    var hasTPM: Bool
    var drives: [Drive]
    // Network[0].MacAddress.
    var macAddress: MACAddress?
    var isApple: Bool
    // System.Boot.OperatingSystem of an Apple backend: macOS or Linux; nil for None or anything else.
    var operatingSystem: GuestOperatingSystem?
    // Its app starts a kernel file without UEFI.
    var bootsKernel: Bool
    var hardwareModel: Data?
    var machineIdentifier: Data?
    // The entry of AuxiliaryStoragePath, under Data/.
    var auxiliaryStorage: String?

    // A config.plist with a Backend and Drives is a machine's; another is not.
    init?(_ data: Data) throws(ImportProblem) {
        guard data.count <= Self.largestFile else { throw .malformed(.settingsPlist) }
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw .malformed(.settingsPlist)
        }
        guard let root = object as? [String: Any], let backend = root["Backend"] as? String,
            let drives = root["Drive"] as? [Any]
        else { return nil }
        isApple = backend == Self.appleBackend
        let information = root["Information"] as? [String: Any]
        let system = root["System"] as? [String: Any]
        let qemu = root["QEMU"] as? [String: Any]
        name = (information?["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let arguments = (qemu?["AdditionalArguments"] as? [Any])?.compactMap { $0 as? String } ?? []
        uuidOverridden = Self.overridesUUID(arguments)
        systemUUID = (information?["UUID"] as? String).flatMap(UUID.init(uuidString:)).flatMap {
            $0.isUsableSystemUUID ? $0 : nil
        }
        cpuCount = Self.integer(system?["CPUCount"]).flatMap { (1...1024).contains($0) ? $0 : nil }
        memorySize = Self.integer(system?["MemorySize"]).flatMap {
            (1...(64 << 20)).contains($0) ? UInt64($0) << 20 : nil
        }
        hasTPM = qemu?["TPMDevice"] as? Bool ?? false
        let networks = root["Network"] as? [Any]
        macAddress = ((networks?.first as? [String: Any])?["MacAddress"] as? String)
            .flatMap(MACAddress.init).flatMap { $0.isMulticast ? nil : $0 }
        let boot = system?["Boot"] as? [String: Any]
        let platform = system?["MacPlatform"] as? [String: Any]
        operatingSystem = nil
        bootsKernel = false
        hardwareModel = nil
        machineIdentifier = nil
        auxiliaryStorage = nil
        if isApple {
            switch boot?["OperatingSystem"] as? String {
            case "macOS": operatingSystem = .macOS
            case "Linux": operatingSystem = .linux
            default: operatingSystem = nil
            }
            let kernel = (boot?["LinuxKernelPath"] as? String).map { !$0.isEmpty } ?? false
            bootsKernel = kernel && (boot?["UEFIBoot"] as? Bool) != true
            hardwareModel = platform?["HardwareModel"] as? Data
            machineIdentifier = platform?["MachineIdentifier"] as? Data
            if let path = platform?["AuxiliaryStoragePath"] as? String {
                guard Self.isOneName(path) else { throw .malformed(.settingsPlist) }
                auxiliaryStorage = "Data/\(path)"
            }
        }
        guard drives.count <= Self.mostDrives else { throw .malformed(.settingsPlist) }
        let apple = isApple
        self.drives = drives.compactMap { item -> Drive? in
            guard let drive = item as? [String: Any] else { return nil }
            let imageName = (drive["ImageName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if apple {
                // A read-only drive with an image is installer media; one without lies outside the bundle.
                let readOnly = drive["ReadOnly"] as? Bool ?? (imageName == nil)
                let nvme = drive["Nvme"] as? Bool ?? false
                return Drive(
                    imageName: imageName, isDisk: imageName != nil && !readOnly, controller: nvme ? .nvme : .virtio)
            }
            guard let imageName else { return nil }
            let type = drive["ImageType"] as? String
            let controller: ImportController? =
                switch (drive["Interface"] as? String)?.lowercased() {
                case "nvme": .nvme
                case "virtio": .virtio
                case "scsi": .scsi
                case "ide": .ide
                default: nil
                }
            return Drive(imageName: imageName, isDisk: type == "Disk", controller: controller)
        }
    }

    // One name under Data/: no slash, no dot or dot-dot.
    static func isOneName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".." && name.utf8.count <= 255
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
            !CFNumberIsFloatType(number)
        else { return nil }
        return number.intValue
    }

    static func overridesUUID(_ arguments: [String]) -> Bool {
        let words = arguments.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        if words.contains(where: { $0 == "-uuid" || $0 == "--uuid" }) { return true }
        for (index, word) in words.enumerated() where word == "-smbios" || word == "--smbios" {
            if index + 1 < words.count, words[index + 1].lowercased().contains("uuid=") { return true }
        }
        return false
    }
}

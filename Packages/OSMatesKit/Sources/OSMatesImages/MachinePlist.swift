import Foundation
import OSMatesDomain

// A machine bundle's config.plist, read for the identity, the resources and the disks (ADR-0117). A value of the wrong
// type counts as absent; `-uuid` or `-smbios ...uuid=` among the extra arguments makes the UUID unknown, as QEMU then
// takes that one.
struct MachinePlist: Equatable {
    struct Drive: Equatable {
        var imageName: String
        var isDisk: Bool
        var controller: ImportController?
    }

    static let fileName = "config.plist"
    static let largestFile = 1 << 20
    static let mostDrives = 64

    var name: String?
    var systemUUID: UUID?
    var uuidOverridden: Bool
    var cpuCount: Int?
    var memorySize: UInt64?
    var hasTPM: Bool
    var drives: [Drive]

    // A config.plist with a Backend and Drives is a machine's; another is not.
    init?(_ data: Data) throws(ImportProblem) {
        guard data.count <= Self.largestFile else { throw .malformed(.settingsPlist) }
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw .malformed(.settingsPlist)
        }
        guard let root = object as? [String: Any], root["Backend"] is String, let drives = root["Drive"] as? [Any]
        else { return nil }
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
        guard drives.count <= Self.mostDrives else { throw .malformed(.settingsPlist) }
        self.drives = drives.compactMap { item -> Drive? in
            guard let drive = item as? [String: Any], let imageName = drive["ImageName"] as? String,
                !imageName.isEmpty
            else { return nil }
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

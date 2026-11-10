import Foundation

// What a disk image the person hands over or names by URL holds, told by its content, never by its name (ADR-0090).
public enum DiskImageFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case qcow2, raw, asif, xz

    // How much of the file's start and end `detect` reads: ISO 9660's descriptor sits at 32 KiB, and the footers of VHD
    // and UDIF fill the last 512 bytes.
    public static let headLength = 64 << 10
    public static let tailLength = 512
    public static let smallestRaw: UInt64 = 1 << 20

    public static func detect(head: Data, tail: Data, size: UInt64) throws(DiskImageProblem) -> DiskImageFormat {
        if let format = try identify(head: head, tail: tail) { return format }
        guard size % 512 == 0, size >= smallestRaw else { throw .rawSize(size) }
        guard size <= MachineConfiguration.maximumDiskSize else { throw .tooLarge(size) }
        return .raw
    }

    // A format or a refusal told by magic, or nil for what may be RAW; an xz stream's content is told this way too.
    public static func identify(head: Data, tail: Data) throws(DiskImageProblem) -> DiskImageFormat? {
        let head = [UInt8](head)
        let tail = [UInt8](tail)
        func starts(_ magic: [UInt8], at offset: Int = 0) -> Bool {
            head.count >= offset + magic.count && Array(head[offset..<offset + magic.count]) == magic
        }
        if starts([0x51, 0x46, 0x49, 0xFB]) { return .qcow2 }
        if starts(Array("shdw".utf8)) { return .asif }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if starts(Array("encrcdsa".utf8)) { throw .encryptedAppleImage }
        if starts([0x1F, 0x8B]) { throw .gzip }
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { throw .zstd }
        if starts(Array("BZh".utf8)) { throw .bzip2 }
        if starts(Array("KDMV".utf8)) || starts(Array("# Disk DescriptorFile".utf8)) { throw .vmdk }
        if starts(Array("vhdxfile".utf8)) { throw .vhdx }
        // A dynamic VHD has a copy of its footer at the start; a fixed one has it only at the end.
        if starts(Array("conectix".utf8)) || tail.starts(with: Array("conectix".utf8)) { throw .vhd }
        if tail.count == tailLength, tail.starts(with: Array("koly".utf8)) { throw .udif }
        if starts(Array("CD001".utf8), at: 0x8001) { throw .installerDisc }
        return nil
    }

    public var kind: String {
        switch self {
        case .qcow2: "a qcow2 image"
        case .raw: "a RAW disk"
        case .asif: "an ASIF image"
        case .xz: "an xz stream"
        }
    }
}

// What the unpacker found: the file's size and format, and for a disk it read, the disk's size, the bytes its blocks
// with data take and where the firmware finds its loader. Inspection of xz and ASIF names the format only.
public struct DiskImageInfo: Codable, Hashable, Sendable {
    public var format: DiskImageFormat
    public var fileSize: UInt64?
    public var virtualSize: UInt64?
    public var allocated: UInt64?
    public var bootLoader: String?
    // The db certificates of Virtualization.framework's default Secure Boot keys that the loader's signatures reach, by
    // name; empty when no signature reaches one or the loader was not read whole, nil when the image was not checked
    // (ADR-0167).
    public var loaderSigners: [String]?

    public init(
        format: DiskImageFormat, fileSize: UInt64? = nil, virtualSize: UInt64? = nil, allocated: UInt64? = nil,
        bootLoader: String? = nil, loaderSigners: [String]? = nil
    ) {
        self.format = format
        self.fileSize = fileSize
        self.virtualSize = virtualSize
        self.allocated = allocated
        self.bootLoader = bootLoader
        self.loaderSigners = loaderSigners
    }

    // What the image takes once unpacked, at most the disk it becomes: its blocks with data, or about four times the
    // file until they are known.
    public func unpackedSize(disk: UInt64) -> UInt64 {
        allocated ?? min((fileSize ?? 0).multipliedReportingOverflow(by: 4).partialValue, disk)
    }
}

// Why a disk image is refused, with what was found and the fix.
public enum DiskImageProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case gzip
    case zstd
    case bzip2
    case vmdk
    case vhd
    case vhdx
    case udif
    case encryptedAppleImage
    case installerDisc
    case rawSize(UInt64)
    case tooLarge(UInt64)
    case qcow2Version(UInt32)
    case qcow2BackingFile
    case qcow2ExternalDataFile
    case qcow2Encrypted
    case qcow2Zstd
    case qcow2Corrupt
    case qcow2Features(UInt64)
    case malformed(String)
    case truncated
    case archive(String)
    case noDisk
    case noPartitionTable
    case gptFor4096ByteSectors
    case damagedPrimaryGPT(String)
    case noFATVolume
    case damagedFATVolume(String)
    case x86Only
    // The first folders found and how many more.
    case bootEntryOnly([String], more: Int)
    case insideXZ(String)
    case loaderForMachine(UInt16)
    case noLoader
    // The Windows boot check's (ADR-0117).
    case notWindows
    case windowsForMachine(UInt16)

    public var description: String {
        switch self {
        case .gzip:
            "It is gzip-compressed: decompress it with gunzip first and use the disk image inside."
        case .zstd:
            "It is zstd-compressed: decompress it with zstd -d first and use the disk image inside."
        case .bzip2:
            "It is bzip2-compressed: decompress it with bunzip2 first and use the disk image inside."
        case .vmdk:
            "It is a VMDK disk image: convert it with qemu-img convert -O raw <file> disk.raw first."
        case .vhd:
            "It is a VHD disk image: convert it with qemu-img convert -O raw <file> disk.raw first."
        case .vhdx:
            "It is a VHDX disk image: convert it with qemu-img convert -O raw <file> disk.raw first."
        case .udif:
            "It is an Apple disk image (UDIF): convert it with diskutil image create from --format RAW <file> "
                + "disk.img first."
        case .encryptedAppleImage:
            "It is an encrypted Apple disk image, and OSMates asks no passphrase: make an unencrypted copy with "
                + "diskutil image create from --format RAW <file> disk.img and use that."
        case .installerDisc:
            "It is an ISO 9660 disc, an installer, not a disk image: OSMates makes Linux machines from cloud disk "
                + "images, such as the vendor's qcow2 or RAW image."
        case .rawSize(let size):
            "It is no disk image OSMates knows, and as a RAW disk its \(size) bytes are not at least 1 MiB in whole "
                + "512-byte blocks."
        case .tooLarge(let size):
            "Its disk is \(DiskGrowth.spoken(size)), larger than the "
                + "\(DiskGrowth.spoken(MachineConfiguration.maximumDiskSize)) a machine's disk can have."
        case .qcow2Version(let version):
            "It is qcow2 version \(version), and OSMates reads versions 2 and 3: convert it with qemu-img convert "
                + "-O raw <file> disk.raw first."
        case .qcow2BackingFile:
            "It is a qcow2 image with a backing file, so it holds only changes: make a whole image with qemu-img "
                + "convert -O qcow2 <file> whole.qcow2 first."
        case .qcow2ExternalDataFile:
            "Its data is in an external data file: make a whole image with qemu-img convert -O qcow2 <file> "
                + "whole.qcow2 first."
        case .qcow2Encrypted:
            "It is an encrypted qcow2 image: make an unencrypted copy with qemu-img convert first."
        case .qcow2Zstd:
            "Its clusters are compressed with zstd, which macOS cannot decode: convert it with qemu-img convert -O "
                + "qcow2 -c -o compression_type=zlib <file> new.qcow2, or -O raw, first."
        case .qcow2Corrupt:
            "QEMU marked it corrupt: repair it with qemu-img check -r all <file> first."
        case .qcow2Features(let bits):
            "It uses qcow2 features OSMates does not read (incompatible bits \(String(bits, radix: 2))): convert it "
                + "with qemu-img convert -O raw <file> disk.raw first."
        case .malformed(let reason):
            "It is damaged: \(reason)."
        case .truncated:
            "It ends early: the file is cut short."
        case .archive(let reason):
            "Its archive is not one OSMates reads: \(reason)."
        case .noDisk:
            "Its archive holds no disk.raw, and not exactly one file, so OSMates cannot tell which is the disk."
        case .noPartitionTable:
            "The disk has no partition table and no FAT volume, so a machine's firmware finds nothing to start."
        case .gptFor4096ByteSectors:
            "Its partition table is laid out for 4096-byte sectors, and a machine's disk has 512-byte sectors."
        case .damagedPrimaryGPT(let reason):
            "Its primary partition table is damaged (\(reason)). The firmware would read the backup at the disk's "
                + "last block, and a machine's disk grows past the image's end: repair it with sgdisk or gdisk first."
        case .noFATVolume:
            "No partition holds a FAT file system, where a machine's firmware looks for \\EFI\\BOOT\\BOOTAA64.EFI."
        case .damagedFATVolume(let reason):
            "Its FAT volume is damaged: \(reason)."
        case .x86Only:
            "It is an x86_64 image: it has \\EFI\\BOOT\\BOOTX64.EFI and no BOOTAA64.EFI. OSMates runs arm64 Linux: "
                + "use the vendor's arm64 (aarch64) image."
        case .bootEntryOnly(let folders, let more):
            "It starts only from a boot entry its installer wrote ("
                + folders.map { "\\EFI\\\($0)" }.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
                + "), which a new machine's firmware does not have: it has no \\EFI\\BOOT\\BOOTAA64.EFI. Use the "
                + "vendor's cloud image."
        case .loaderForMachine(let machine):
            "Its \\EFI\\BOOT\\BOOTAA64.EFI is a program for machine 0x\(String(machine, radix: 16, uppercase: true)), "
                + "not for arm64 (0xAA64)."
        case .noLoader:
            "No FAT volume holds \\EFI\\BOOT\\BOOTAA64.EFI, which a new machine's firmware starts."
        case .notWindows:
            "No EFI system partition holds \\EFI\\Microsoft\\Boot\\bootmgfw.efi, which starts Windows."
        case .windowsForMachine(let machine):
            "Its \\EFI\\Microsoft\\Boot\\bootmgfw.efi is a program for machine "
                + "0x\(String(machine, radix: 16, uppercase: true)), not for arm64 (0xAA64)."
        case .insideXZ(let kind):
            "It is \(kind) compressed with xz: decompress it with unxz first and use the file inside."
        }
    }

    // What a refusal by magic says the file is.
    public var kind: String? {
        switch self {
        case .gzip: "a gzip file"
        case .zstd: "a zstd file"
        case .bzip2: "a bzip2 file"
        case .vmdk: "a VMDK disk image"
        case .vhd: "a VHD disk image"
        case .vhdx: "a VHDX disk image"
        case .udif: "an Apple disk image (UDIF)"
        case .encryptedAppleImage: "an encrypted Apple disk image"
        case .installerDisc: "an ISO 9660 disc"
        default: nil
        }
    }
}

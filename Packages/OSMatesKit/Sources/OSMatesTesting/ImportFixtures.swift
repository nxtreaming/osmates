import Compression
import Foundation
import OSMatesDomain

// Other apps' machine files as OSMates' own writers make them for the import's tests (ADR-0117): hosted sparse VMDK
// extents with an embedded descriptor, plain or compressed, with the grain directory in the header or at the end, flat
// extents, delta disks, VMX files, the expanding image and its DiskDescriptor.xml under a neutral root, and
// config.plist. qemu-img writes the formats it can; these write the rest.
public enum ImportFixtures {
    public static let sector = 512

    // MARK: - VMDK

    public struct SparseOptions: Sendable {
        public var grainSectors = 128
        public var gtesPerGT = 512
        public var cid: UInt32 = 0x1234_5678
        public var parentCID: UInt32 = 0xFFFF_FFFF
        public var parentHint: String?
        public var createType = "monolithicSparse"
        public var compressed = false
        public var gdAtEnd = false
        public var uncleanShutdown = false
        public var encryptionLines = false
        // Grains whose table entry is 1, which reads zeros over a parent.
        public var zeroedGrains: Set<Int> = []
        // Grains written whatever they hold; nil writes the grains with data.
        public var grains: Set<Int>?
        public var version: UInt32 = 1

        public init() {}
    }

    // A monolithic sparse or stream-optimized VMDK of `disk`, whose embedded descriptor names `name`.
    public static func sparseVMDK(_ disk: Data, name: String, _ options: SparseOptions = SparseOptions()) -> Data {
        precondition(disk.count % sector == 0)
        let capacity = disk.count / sector
        let grainBytes = options.grainSectors * sector
        let grainCount = (capacity + options.grainSectors - 1) / options.grainSectors
        let perTable = options.gtesPerGT
        let tableCount = (grainCount + perTable - 1) / perTable
        let descriptorSectors = 20
        let descriptorStart = 1
        var flags: UInt32 = 1
        if !options.zeroedGrains.isEmpty { flags |= 1 << 2 }
        if options.compressed { flags = 1 | 1 << 16 | 1 << 17 }
        var descriptor = descriptorText(
            capacity: capacity, type: "SPARSE", file: name,
            createType: options.compressed
                ? "streamOptimized"
                : options
                    .createType, cid: options.cid, parentCID: options.parentCID, parentHint: options.parentHint,
            encryption: options.encryptionLines)
        descriptor.append(Data(count: descriptorSectors * sector - descriptor.count))
        var file = Data(count: (descriptorStart + descriptorSectors) * sector)
        var tables = [[UInt32]](repeating: [UInt32](repeating: 0, count: perTable), count: tableCount)
        let tableSectors = (perTable * 4 + sector - 1) / sector
        let directorySectors = (tableCount * 4 + sector - 1) / sector
        // A plain extent keeps its directory and tables before its grains, as the hosted writer does; a stream keeps
        // them after its grains.
        var gdSector = file.count / sector
        if !options.compressed {
            file.append(Data(count: (directorySectors + tableCount * tableSectors) * sector))
        }
        func grainData(_ index: Int) -> Data {
            let start = index * grainBytes
            var data = disk.subdata(in: start..<min(start + grainBytes, disk.count))
            data.append(Data(count: grainBytes - data.count))
            return data
        }
        for index in 0..<grainCount {
            if options.zeroedGrains.contains(index) {
                tables[index / perTable][index % perTable] = 1
                continue
            }
            let data = grainData(index)
            let wanted = options.grains.map { $0.contains(index) } ?? data.contains { $0 != 0 }
            guard wanted else { continue }
            if options.compressed {
                let last = min(grainBytes, disk.count - index * grainBytes)
                let packed = zlib(data.prefix(last))
                var marker = Data(count: 12)
                put(&marker, UInt64(index * options.grainSectors), at: 0)
                put(&marker, UInt32(packed.count), at: 8)
                let sectorStart = file.count / sector
                file.append(marker + packed)
                pad(&file)
                tables[index / perTable][index % perTable] = UInt32(sectorStart)
            } else {
                // Grains start on grain boundaries of the file, as the hosted writer keeps them.
                pad(&file, to: grainBytes)
                tables[index / perTable][index % perTable] = UInt32(file.count / sector)
                file.append(data)
            }
        }
        pad(&file)
        var tableStart = options.compressed ? file.count / sector : gdSector + directorySectors
        if options.compressed {
            file.append(Data(count: tableCount * tableSectors * sector))
        }
        var directory: [UInt32] = []
        for table in tables {
            directory.append(UInt32(tableStart))
            var bytes = Data()
            for entry in table {
                append(&bytes, entry)
            }
            file.replaceSubrange(tableStart * sector..<tableStart * sector + bytes.count, with: bytes)
            tableStart += tableSectors
        }
        if options.compressed {
            gdSector = file.count / sector
            file.append(Data(count: directorySectors * sector))
        }
        var directoryBytes = Data()
        for entry in directory {
            append(&directoryBytes, entry)
        }
        file.replaceSubrange(gdSector * sector..<gdSector * sector + directoryBytes.count, with: directoryBytes)
        let header = sparseHeader(
            capacity: capacity, grainSectors: options.grainSectors, gtesPerGT: perTable,
            descriptor: (descriptorStart, descriptorSectors), gd: options.gdAtEnd ? UInt64.max : UInt64(gdSector),
            flags: flags, unclean: options.uncleanShutdown, compressed: options.compressed, version: options.version)
        file.replaceSubrange(0..<sector, with: header)
        file.replaceSubrange(
            descriptorStart * sector..<(descriptorStart + descriptorSectors) * sector, with: descriptor)
        if options.gdAtEnd {
            // The footer marker's value is the sector of header after it, as stream writers set it.
            var footer = Data(count: sector)
            put(&footer, UInt64(1), at: 0)
            put(&footer, UInt32(3), at: 12)
            file.append(footer)
            file.append(
                sparseHeader(
                    capacity: capacity, grainSectors: options.grainSectors, gtesPerGT: perTable,
                    descriptor: (descriptorStart, descriptorSectors), gd: UInt64(gdSector), flags: flags,
                    unclean: options.uncleanShutdown, compressed: options.compressed, version: options.version))
            file.append(Data(count: sector))
        }
        return file
    }

    static func sparseHeader(
        capacity: Int, grainSectors: Int, gtesPerGT: Int, descriptor: (Int, Int), gd: UInt64, flags: UInt32,
        unclean: Bool, compressed: Bool, version: UInt32
    ) -> Data {
        var header = Data(count: sector)
        header.replaceSubrange(0..<4, with: Data("KDMV".utf8))
        put(&header, compressed ? UInt32(3) : version, at: 4)
        put(&header, flags, at: 8)
        put(&header, UInt64(capacity), at: 12)
        put(&header, UInt64(grainSectors), at: 20)
        put(&header, UInt64(descriptor.0), at: 28)
        put(&header, UInt64(descriptor.1), at: 36)
        put(&header, UInt32(gtesPerGT), at: 44)
        put(&header, UInt64(0), at: 48)
        put(&header, gd, at: 56)
        put(&header, UInt64(128), at: 64)
        header[72] = unclean ? 1 : 0
        header.replaceSubrange(73..<77, with: [0x0A, 0x20, 0x0D, 0x0A])
        put(&header, UInt16(compressed ? 1 : 0), at: 77)
        return header
    }

    // A bare sparse extent of `capacity` bytes: every directory entry names one table, and every other
    // of its 4 KiB grains is allocated, all at one place in the file.
    public static func sharedTableVMDK(capacity: Int) -> Data {
        let (grain, perTable) = (8, 512)
        let entries = capacity / sector / (grain * perTable)
        let table = 1 + (entries * 4 + sector - 1) / sector
        let data = table + perTable * 4 / sector
        var file = sparseHeader(
            capacity: capacity / sector, grainSectors: grain, gtesPerGT: perTable, descriptor: (0, 0), gd: 1, flags: 1,
            unclean: false, compressed: false, version: 1)
        for _ in 0..<entries { append(&file, UInt32(table)) }
        pad(&file)
        for index in 0..<perTable { append(&file, UInt32(index % 2 == 0 ? data : 0)) }
        file.append(Data(repeating: 1, count: grain * sector))
        return file
    }

    // A qcow2 image of `size` bytes in 512-byte clusters: every L1 entry names one L2 table, and every other of its
    // clusters is allocated, all at one place in the file.
    public static func sharedTableQCOW2(size: Int) -> Data {
        let (cluster, perTable) = (512, 64)
        let entries = size / (cluster * perTable)
        let table = cluster + (entries * 8 + cluster - 1) / cluster * cluster
        func big<Value: FixedWidthInteger>(_ value: Value) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        var file = Data([0x51, 0x46, 0x49, 0xFB]) + big(UInt32(2)) + big(UInt64(0)) + big(UInt32(0)) + big(UInt32(9))
        file += big(UInt64(size)) + big(UInt32(0)) + big(UInt32(entries)) + big(UInt64(cluster))
        file.append(Data(count: cluster - file.count))
        for _ in 0..<entries { file += big(UInt64(table)) }
        pad(&file, to: cluster)
        for index in 0..<perTable { file += big(index % 2 == 0 ? UInt64(table + cluster) : 0) }
        file.append(Data(repeating: 1, count: cluster))
        return file
    }

    public static func descriptorText(
        capacity: Int, type: String, file: String, createType: String, cid: UInt32 = 0x1234_5678,
        parentCID: UInt32 = 0xFFFF_FFFF, parentHint: String? = nil, encryption: Bool = false,
        extents: [String]? = nil
    ) -> Data {
        var lines = [
            "# Disk DescriptorFile", "version=1", "encoding=\"UTF-8\"", String(format: "CID=%08x", cid),
            String(format: "parentCID=%08x", parentCID), "createType=\"\(createType)\"",
        ]
        if let parentHint {
            lines.append("parentFileNameHint=\"\(parentHint)\"")
        }
        lines += ["", "# Extent description"]
        lines += extents ?? ["RW \(capacity) \(type) \"\(file)\"" + (type == "FLAT" ? " 0" : "")]
        lines += [
            "", "# The Disk Data Base", "#DDB", "", "ddb.virtualHWVersion = \"21\"", "ddb.adapterType = \"lsilogic\"",
        ]
        if encryption {
            lines += [
                "encryption.keySafe = \"key/list/(pair/(phrase/fixture/pass2key%3dPBKDF2%2dHMAC%2dSHA%2d256))\"",
                "encryption.data = \"QUJDREVGR0hJSktMTU5PUA==\"",
            ]
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    // A split disk whose descriptor mixes a sparse extent, a flat one, a zero one and a sparse one, a quarter of `disk`
    // each, by file name; the zero extent's quarter of `disk` is to hold zeros.
    public static func mixedExtentsVMDK(_ disk: Data, name: String) -> [String: Data] {
        precondition(disk.count % (4 * sector) == 0)
        let quarter = disk.count / 4
        let sectors = quarter / sector
        let stem = (name as NSString).deletingPathExtension
        let (first, flat, last) = ("\(stem)-s001.vmdk", "\(stem)-f001.vmdk", "\(stem)-s002.vmdk")
        return [
            name: descriptorText(
                capacity: disk.count / sector, type: "SPARSE", file: first, createType: "twoGbMaxExtentSparse",
                extents: [
                    "RW \(sectors) SPARSE \"\(first)\"", "RW \(sectors) FLAT \"\(flat)\" 0", "RW \(sectors) ZERO",
                    "RW \(sectors) SPARSE \"\(last)\"",
                ]),
            first: sparseVMDK(disk.subdata(in: 0..<quarter), name: first),
            flat: disk.subdata(in: quarter..<2 * quarter),
            last: sparseVMDK(disk.subdata(in: 3 * quarter..<4 * quarter), name: last),
        ]
    }

    // A descriptor file and its flat extent, as monolithicFlat writes them.
    public static func flatVMDK(_ disk: Data, flatName: String) -> (descriptor: Data, flat: Data) {
        (
            descriptorText(capacity: disk.count / sector, type: "FLAT", file: flatName, createType: "monolithicFlat"),
            disk
        )
    }

    // RFC 1950: a zlib header, raw DEFLATE from Compression, and the Adler-32 of the data.
    public static func zlib(_ data: Data) -> Data {
        let input = [UInt8](data)
        var output = [UInt8](repeating: 0, count: input.count + 1024)
        let written = output.withUnsafeMutableBufferPointer { buffer in
            input.withUnsafeBufferPointer { bytes in
                guard let target = buffer.baseAddress, let source = bytes.baseAddress else { return 0 }
                return compression_encode_buffer(target, buffer.count, source, bytes.count, nil, COMPRESSION_ZLIB)
            }
        }
        var result = Data([0x78, 0x9C]) + Data(output.prefix(written))
        let adler = adler32(input)
        result.append(contentsOf: [
            UInt8(adler >> 24), UInt8(adler >> 16 & 0xFF), UInt8(adler >> 8 & 0xFF), UInt8(adler & 0xFF),
        ])
        return result
    }

    public static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return b << 16 | a
    }

    // MARK: - VMX and config.plist

    public struct VMXDisk: Sendable {
        public var device: String
        public var file: String
        public var deviceType: String?
        public var present: Bool

        public init(_ device: String, _ file: String, deviceType: String? = nil, present: Bool = true) {
            self.device = device
            self.file = file
            self.deviceType = deviceType
            self.present = present
        }
    }

    // A VMX file; `encrypted` leaves only the plaintext keys a partly encrypted file keeps and adds a key safe and an
    // encrypted part of random bytes.
    public static func vmx(
        name: String = "Windows 11", uuidBIOS: String? = "42 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b 1e",
        cpus: Int? = 4, memoryMiB: Int? = 6144, disks: [VMXDisk] = [VMXDisk("nvme0:0", "Windows 11.vmdk")],
        tpm: Bool = true, checkpoint: String? = nil, encrypted: Bool = false, macAddress: String? = nil,
        generatedMACAddress: String? = nil
    ) -> Data {
        var lines = [".encoding = \"UTF-8\"", "config.version = \"8\"", "displayName = \"\(name)\""]
        if encrypted {
            lines += [
                "vmx.encryptionType = \"partial\"",
                "encryption.keySafe = \"key/list/(pair/(phrase/fixture/pass2key%3dPBKDF2%2dHMAC%2dSHA%2d256))\"",
                "encryption.data = \"" + Data((0..<96).map { UInt8(($0 * 37 + 11) % 256) }).base64EncodedString()
                    + "\"",
            ]
        } else {
            if let uuidBIOS { lines.append("uuid.bios = \"\(uuidBIOS)\"") }
            if let cpus { lines.append("numvcpus = \"\(cpus)\"") }
            if let memoryMiB { lines.append("memsize = \"\(memoryMiB)\"") }
            for disk in disks {
                lines.append("\(disk.device).present = \"\(disk.present ? "TRUE" : "FALSE")\"")
                lines.append("\(disk.device).fileName = \"\(disk.file)\"")
                if let type = disk.deviceType { lines.append("\(disk.device).deviceType = \"\(type)\"") }
            }
            if let checkpoint { lines.append("checkpoint.vmState = \"\(checkpoint)\"") }
            if let macAddress { lines.append("ethernet0.address = \"\(macAddress)\"") }
            if let generatedMACAddress { lines.append("ethernet0.generatedAddress = \"\(generatedMACAddress)\"") }
        }
        if tpm { lines.append("vtpm.present = \"TRUE\"") }
        lines.append("firmware = \"efi\"")
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    public struct PlistDrive: Sendable {
        public var imageName: String
        public var imageType: String
        public var interface: String

        public init(_ imageName: String, imageType: String = "Disk", interface: String = "NVMe") {
            self.imageName = imageName
            self.imageType = imageType
            self.interface = interface
        }
    }

    // A machine bundle's config.plist with the keys its maker's source names (ADR-0117).
    public static func machinePlist(
        name: String = "Windows", uuid: String? = "B6D43842-9000-753E-9406-B310EAFA2B1E", cpus: Int = 4,
        memoryMiB: Int = 6144, drives: [PlistDrive] = [PlistDrive("disk.qcow2")], tpm: Bool = true,
        arguments: [String] = [], binary: Bool = false, macAddress: String? = nil
    ) throws -> Data {
        var information: [String: Any] = ["Name": name]
        information["UUID"] = uuid
        var plist: [String: Any] = [
            "Backend": "QEMU", "ConfigurationVersion": 4, "Information": information,
            "System": ["CPUCount": cpus, "MemorySize": memoryMiB, "Architecture": "aarch64"],
            "QEMU": ["TPMDevice": tpm, "AdditionalArguments": arguments, "RTCLocalTime": true],
            "Drive": drives.map {
                ["ImageName": $0.imageName, "ImageType": $0.imageType, "Interface": $0.interface] as [String: Any]
            },
        ]
        if let macAddress {
            plist["Network"] = [["Mode": "Shared", "MacAddress": macAddress]]
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: binary ? .binary : .xml, options: 0)
    }

    // A drive of a config.plist whose Backend is Apple: an image under Data/ unless it is external, read-only for
    // installer media, and on NVMe or virtio.
    public struct AppleDrive: Sendable {
        public var imageName: String?
        public var readOnly: Bool
        public var nvme: Bool

        public init(_ imageName: String?, readOnly: Bool = false, nvme: Bool = false) {
            self.imageName = imageName
            self.readOnly = readOnly
            self.nvme = nvme
        }
    }

    // A config.plist whose Backend is Apple, with the keys its maker's published source names (ADR-0147 point 4):
    // macOS keeps its platform's data in it and its auxiliary storage under Data/; Linux boots through UEFI unless
    // `kernel` names a kernel file.
    public static func applePlist(
        system: String = "macOS", name: String = "Mac", drives: [AppleDrive] = [AppleDrive("disk.img")],
        hardwareModel: Data? = Data("model".utf8), machineIdentifier: Data? = Data("identifier".utf8),
        auxiliaryStorage: String? = "AuxiliaryStorage", macAddress: String? = nil, kernel: String? = nil
    ) throws -> Data {
        var boot: [String: Any] = ["OperatingSystem": system, "UEFIBoot": kernel == nil]
        if let kernel { boot["LinuxKernelPath"] = kernel }
        var settings: [String: Any] = ["CPUCount": 4, "MemorySize": 8192, "Architecture": "aarch64", "Boot": boot]
        if system == "macOS" {
            var platform: [String: Any] = [:]
            platform["HardwareModel"] = hardwareModel
            platform["MachineIdentifier"] = machineIdentifier
            platform["AuxiliaryStoragePath"] = auxiliaryStorage
            settings["MacPlatform"] = platform
        }
        var plist: [String: Any] = [
            "Backend": "Apple", "ConfigurationVersion": 4, "Information": ["Name": name], "System": settings,
            "Drive": drives.map { drive -> [String: Any] in
                var item: [String: Any] = [
                    "ReadOnly": drive.readOnly, "Nvme": drive.nvme, "Identifier": UUID().uuidString,
                ]
                item["ImageName"] = drive.imageName
                return item
            },
        ]
        if let macAddress {
            plist["Network"] = [["Mode": "Shared", "MacAddress": macAddress]]
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    // MARK: - Expanding images

    public struct ExpandingOptions: Sendable {
        // Sectors in a cluster.
        public var clusterSectors = 128
        public var extendedMagic = true
        public var inUse: UInt32 = 0x312E_3276
        public var emptyFlag = false
        public var extraEntries = 0
        // Clusters written whatever they hold; nil writes the clusters with data.
        public var clusters: Set<Int>?
        public var dataOffsetZero = false

        public init() {}
    }

    // An expanding image by QEMU's docs/interop of the format: a header, the block table, then the clusters.
    public static func expandingImage(_ disk: Data, _ options: ExpandingOptions = ExpandingOptions()) -> Data {
        let clusterBytes = options.clusterSectors * sector
        let sectors = disk.count / sector
        let needed = (sectors + options.clusterSectors - 1) / options.clusterSectors
        let entries = needed + options.extraEntries
        let tableEnd = 64 + entries * 4
        let unit = options.extendedMagic ? clusterBytes : sector
        let dataStart = (tableEnd + unit - 1) / unit * unit
        var image = Data(count: dataStart)
        var header = Data(count: 64)
        header.replaceSubrange(
            0..<16, with: Data((options.extendedMagic ? "WithouFreSpacExt" : "WithoutFreeSpace").utf8))
        put(&header, UInt32(2), at: 16)
        put(&header, UInt32(16), at: 20)
        put(&header, UInt32(max(1, sectors / (16 * 32))), at: 24)
        put(&header, UInt32(options.clusterSectors), at: 28)
        put(&header, UInt32(entries), at: 32)
        put(&header, UInt64(sectors), at: 36)
        put(&header, options.inUse, at: 44)
        put(&header, UInt32(options.dataOffsetZero ? 0 : dataStart / sector), at: 48)
        put(&header, UInt32(options.emptyFlag ? 1 : 0), at: 52)
        image.replaceSubrange(0..<64, with: header)
        for index in 0..<needed {
            let start = index * clusterBytes
            var data = disk.subdata(in: start..<min(start + clusterBytes, disk.count))
            data.append(Data(count: clusterBytes - data.count))
            let wanted = options.clusters.map { $0.contains(index) } ?? data.contains { $0 != 0 }
            guard wanted else { continue }
            let offset = image.count
            image.append(data)
            let entry = options.extendedMagic ? offset / clusterBytes : offset / sector
            put(&image, UInt32(entry), at: 64 + index * 4)
        }
        return image
    }

    // A RAW disk's data as an expanding image in a file, a megabyte cluster at a time and its zeros skipped, for the
    // Windows suite's .hdd folder of a guest's whole disk.
    public static func writeExpandingImage(fromRAW raw: URL, to image: URL, clusterSectors: Int = 2048) throws {
        let input = try FileHandle(forReadingFrom: raw)
        defer { try? input.close() }
        let size = Int(try input.seekToEnd())
        let clusterBytes = clusterSectors * sector
        let sectors = size / sector
        let entries = (sectors + clusterSectors - 1) / clusterSectors
        let dataStart = (64 + entries * 4 + clusterBytes - 1) / clusterBytes * clusterBytes
        FileManager.default.createFile(atPath: image.path, contents: nil)
        let output = try FileHandle(forWritingTo: image)
        defer { try? output.close() }
        var table = Data(count: entries * 4)
        var next = dataStart
        for index in 0..<entries {
            try input.seek(toOffset: UInt64(index * clusterBytes))
            var data = try input.read(upToCount: clusterBytes) ?? Data()
            guard data.contains(where: { $0 != 0 }) else { continue }
            data.append(Data(count: clusterBytes - data.count))
            try output.seek(toOffset: UInt64(next))
            try output.write(contentsOf: data)
            put(&table, UInt32(next / clusterBytes), at: index * 4)
            next += clusterBytes
        }
        var header = Data(count: 64)
        header.replaceSubrange(0..<16, with: Data("WithouFreSpacExt".utf8))
        put(&header, UInt32(2), at: 16)
        put(&header, UInt32(16), at: 20)
        put(&header, UInt32(max(1, sectors / (16 * 32))), at: 24)
        put(&header, UInt32(clusterSectors), at: 28)
        put(&header, UInt32(entries), at: 32)
        put(&header, UInt64(sectors), at: 36)
        put(&header, UInt32(0x312E_3276), at: 44)
        put(&header, UInt32(dataStart / sector), at: 48)
        try output.seek(toOffset: 0)
        try output.write(contentsOf: header + table)
        try output.truncate(atOffset: UInt64(max(next, dataStart)))
    }

    public struct XMLImage: Sendable {
        public var guid: String
        public var type: String
        public var file: String
        public var parent: String

        public init(guid: String, type: String = "Compressed", file: String, parent: String = noneGUID) {
            self.guid = guid
            self.type = type
            self.file = file
            self.parent = parent
        }
    }

    public static let noneGUID = "{00000000-0000-0000-0000-000000000000}"
    public static let topGUID = "{5fbaabe3-6958-40ff-92a7-860e329aab41}"
    public static let backupGUID = "{704718e1-2314-44c8-9087-d78ed36b0f4e}"

    // DiskDescriptor.xml under a neutral root, whose name OSMates does not read.
    public static func diskDescriptor(
        sectors: Int, blockSize: Int = 128, images: [XMLImage], top: String? = nil, padding: Int = 0,
        encryption: String? = nil, storages: Int = 1, root: String = "DiskImage", doctype: Bool = false
    ) -> Data {
        var xml = "<?xml version='1.0' encoding='UTF-8'?>\n"
        if doctype {
            xml += "<!DOCTYPE \(root) [<!ENTITY a \"aaaa\">]>\n"
        }
        xml += "<\(root) Version=\"1.0\">\n<Disk_Parameters>\n<Disk_size>\(sectors)</Disk_size>\n"
        xml += "<Cylinders>16</Cylinders>\n<PhysicalSectorSize>512</PhysicalSectorSize>\n<Heads>16</Heads>\n"
        xml += "<Sectors>63</Sectors>\n<Padding>\(padding)</Padding>\n"
        if let encryption {
            xml += "<Encryption>\n<Engine>\(encryption)</Engine>\n<Data></Data>\n</Encryption>\n"
        }
        xml += "</Disk_Parameters>\n<StorageData>\n"
        for _ in 0..<storages {
            xml += "<Storage>\n<Start>0</Start>\n<End>\(sectors)</End>\n<Blocksize>\(blockSize)</Blocksize>\n"
            for image in images {
                xml += "<Image>\n<GUID>\(image.guid)</GUID>\n<Type>\(image.type)</Type>\n<File>\(image.file)</File>\n"
                xml += "</Image>\n"
            }
            xml += "</Storage>\n"
        }
        xml += "</StorageData>\n<Snapshots>\n"
        if let top {
            xml += "<TopGUID>\(top)</TopGUID>\n"
        }
        for image in images {
            xml += "<Shot>\n<GUID>\(image.guid)</GUID>\n<ParentGUID>\(image.parent)</ParentGUID>\n</Shot>\n"
        }
        xml += "</Snapshots>\n</\(root)>\n"
        return Data(xml.utf8)
    }

    // MARK: - Bytes

    public static func put<Value: FixedWidthInteger>(_ data: inout Data, _ value: Value, at offset: Int) {
        withUnsafeBytes(of: value.littleEndian) { bytes in
            data.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        }
    }

    static func append<Value: FixedWidthInteger>(_ data: inout Data, _ value: Value) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    static func pad(_ data: inout Data, to unit: Int = sector) {
        let remainder = data.count % unit
        if remainder != 0 {
            data.append(Data(count: unit - remainder))
        }
    }

    // A disk with a pattern in a few places and zeros elsewhere: at 2 MiB, the disk scripts/test/make-import-fixtures.sh
    // writes. It is at least 32 KiB.
    public static func patterned(size: Int = 2 << 20, seed: UInt8 = 0) -> Data {
        var disk = Data(count: size)
        disk.replaceSubrange(0..<4096, with: Data(repeating: 0x41 &+ seed, count: 4096))
        let start = size / 2 + 512
        disk.replaceSubrange(start..<start + 8192, with: Data((0..<8192).map { UInt8(($0 * 7 + 3 + Int(seed)) % 256) }))
        disk.replaceSubrange(size - 4096..<size, with: Data(repeating: 0x5A, count: 4096))
        return disk
    }
}

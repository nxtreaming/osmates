import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// What the import child reads of another app's machine: VMDK descriptors, extents and grains, the expanding image with
// its DiskDescriptor.xml, and a machine folder's settings files beside a disk (ADR-0103, ADR-0117); what the unpacker
// reads of a downloaded or handed image, qcow2, tar and xz (ADR-0090); the vendors' signatures osmatesd checks; and a
// loader's Authenticode signatures (ADR-0167).
enum ImagesFuzzTargets {
    static let all: [FuzzTarget] = [
        VMDKFuzz.target, ExpandingDiskFuzz.target, MachineBundleFuzz.target, QCOW2Fuzz.target, TarFuzz.target,
        XZFuzz.target, OpenPGPFuzz.target, AuthenticodeFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

@Suite struct ImagesFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: ImagesFuzzTargets.names))),
        arguments: ImagesFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: ImagesFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(ImagesFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, ImagesFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(ImagesFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in ImagesFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in ImagesFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["ImagesFuzzTests"] == ImagesFuzzTargets.names)
        #expect(try FuzzCorpus.orphans() == [])
    }
}

// The files of one input, written to a folder of the process's own and read back as a client hands them.
enum FuzzFiles {
    // Where `text` first ends in `bytes`, as an offset in a region that starts at `start`.
    static func offset(after text: String, in bytes: [UInt8], region start: Int = 0) -> Int {
        guard let range = Data(bytes).range(of: Data(text.utf8)) else { fatalError("no \(text) in a fixture") }
        return range.upperBound - start
    }

    static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-import-fuzz-\(getpid())", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    // Surveys the files, then reads the found disk's first and last 64 KiB and its allocated ranges.
    static func survey(_ files: [String: [UInt8]], chosen: String?) {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var handles: [FileHandle] = []
        defer { for handle in handles { try? handle.close() } }
        var inputs: [String: ImageInput] = [:]
        for (name, bytes) in files {
            let url = folder.appending(path: name)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? Data(bytes).write(to: url)) != nil, let handle = try? FileHandle(forReadingFrom: url),
                let input = try? ImageInput(handle)
            else { continue }
            handles.append(handle)
            inputs[name] = input
        }
        let named = NamedFiles(
            folder: folder.path, sourceName: "machine", chosen: chosen, entries: files.keys.sorted(), inputs: inputs)
        // Virtualization.framework's initializers are Apple's code: the platform files' bounds stand in (ADR-0147).
        guard let found = try? MachineImportSurveyor.survey(named, macPlatform: MacPlatformFiles.checkBounds) else {
            return
        }
        guard (try? found.survey.checked()) != nil else { fatalError("import: a survey out of its bounds") }
        guard found.survey.otherDisks.count == found.others.count else { fatalError("import: other disks miscounted") }
        guard case .disk(let disk) = found.disk else { return }
        let tail = disk.size >= 65536 ? disk.size - 65536 : 0
        for offset in [0, tail] {
            if let data = try? disk.read(at: offset, count: Int(min(65536, disk.size - offset))) {
                guard UInt64(data.count) == min(65536, disk.size - offset) else { fatalError("import: a short read") }
            }
        }
        if let ranges = try? disk.allocatedRanges() {
            guard ranges.allSatisfy({ $0.upperBound <= disk.size }) else { fatalError("import: a range past the disk") }
        }
    }
}

// A sparse VMDK with its descriptor, a stream-optimized one, and a delta over a base: headers, descriptors, tables and
// the first grain mutated.
enum VMDKFuzz {
    static let disk = SyntheticDisk.windowsDisk()

    struct Built {
        var files: [String: [UInt8]]
        var top: String
        var mutated: String
        var regions: [Range<Int>]
    }

    static let built: [Built] = {
        let sparse = [UInt8](ImportFixtures.sparseVMDK(disk, name: "disk.vmdk"))
        var options = ImportFixtures.SparseOptions()
        options.compressed = true
        options.gdAtEnd = true
        let stream = [UInt8](ImportFixtures.sparseVMDK(disk, name: "stream.vmdk", options))
        var child = ImportFixtures.SparseOptions()
        child.cid = 0x2222_2222
        child.parentCID = 0x1234_5678
        child.parentHint = "disk.vmdk"
        child.grains = [0]
        let delta = [UInt8](ImportFixtures.sparseVMDK(disk, name: "delta.vmdk", child))
        return [
            Built(files: ["disk.vmdk": sparse], top: "disk.vmdk", mutated: "disk.vmdk", regions: regions(of: sparse)),
            Built(
                files: ["stream.vmdk": stream], top: "stream.vmdk", mutated: "stream.vmdk",
                regions: regions(of: stream) + [stream.count - 1536..<stream.count]),
            Built(
                files: ["disk.vmdk": sparse, "delta.vmdk": delta], top: "delta.vmdk", mutated: "delta.vmdk",
                regions: regions(of: delta)),
        ]
    }()

    // The header, the descriptor, the directory and the first table, and the first grain's first bytes.
    static func regions(of file: [UInt8]) -> [Range<Int>] {
        let gd = Int(LittleEndian.read64(file, 56) & 0xFFFF_FFFF) * 512
        var regions = [0..<80, 512..<1024]
        if gd > 0, gd + 64 <= file.count {
            regions.append(gd..<gd + 64)
            let table = Int(LittleEndian.read32(file, gd)) * 512
            if table > 0, table + 512 <= file.count {
                regions.append(table..<table + 512)
                let grain = Int(LittleEndian.read32(file, table)) * 512
                if grain > 0, grain + 64 <= file.count {
                    regions.append(grain..<grain + 64)
                }
            }
        }
        return regions
    }

    static let target = FuzzTarget(
        name: "vmdk", maximumSize: 2048,
        words: [0, 1, 2, 3, 8, 128, 512, 2048, 0xFFFF_FFFF, UInt64.max, 0x0003_0001],
        tokens: ["KDMV", "createType", "SPARSE", "FLAT", "ZERO", "parentCID", "streamOptimized"].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let made = built[input.choice(built.count)]
        var files = made.files
        guard var file = files[made.mutated] else { return }
        input.patch(&file, regions: made.regions)
        files[made.mutated] = file
        FuzzFiles.survey(files, chosen: made.top)
    }

    static func program(built index: Int, _ patches: [(Int, Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: built[index].regions.count, offset: offset, bytes)
        }
        return program.bytes
    }

    // Each layout whole; a grain size of 7; a directory entry past the file; a CID and an extent's size with a sign.
    static var seeds: [FuzzSeed] {
        let descriptor = built[0].files["disk.vmdk"] ?? []
        let cid = FuzzFiles.offset(after: "\nCID=", in: descriptor, region: 512)
        let sectors = FuzzFiles.offset(after: "\nRW ", in: descriptor, region: 512)
        return [
            FuzzSeed("sparse", program(built: 0, [])),
            FuzzSeed("stream-footer", program(built: 1, [])),
            FuzzSeed("delta", program(built: 2, [])),
            FuzzSeed("grain-size", program(built: 0, [(0, 20, [7])])),
            FuzzSeed("directory", program(built: 0, [(2, 0, [0xFF, 0xFF, 0xFF, 0x7F])])),
            FuzzSeed("signed-numbers", program(built: 0, [(1, cid, Array("+".utf8)), (1, sectors, Array("-".utf8))])),
        ]
    }
}

// An expanding image alone, and a two-image chain under a DiskDescriptor.xml: the header, the table and the XML
// mutated.
enum ExpandingDiskFuzz {
    static let disk = SyntheticDisk.windowsDisk()

    struct Built {
        var files: [String: [UInt8]]
        var chosen: String?
        var mutated: String
        var regions: [Range<Int>]
    }

    static let built: [Built] = {
        let image = [UInt8](ImportFixtures.expandingImage(disk))
        var top = ImportFixtures.ExpandingOptions()
        top.clusters = [0]
        let topImage = [UInt8](ImportFixtures.expandingImage(disk, top))
        let base = "{11111111-2222-3333-4444-555555555555}"
        let xml = [UInt8](
            ImportFixtures.diskDescriptor(
                sectors: disk.count / 512,
                images: [
                    ImportFixtures.XMLImage(guid: base, file: "base.hds"),
                    ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "top.hds", parent: base),
                ]))
        let chain: [String: [UInt8]] = [
            "W.hdd/DiskDescriptor.xml": xml, "W.hdd/base.hds": image, "W.hdd/top.hds": topImage,
        ]
        return [
            Built(files: ["disk.hds": image], chosen: "disk.hds", mutated: "disk.hds", regions: [0..<64, 64..<192]),
            Built(files: chain, chosen: nil, mutated: "W.hdd/DiskDescriptor.xml", regions: [0..<xml.count]),
            Built(files: chain, chosen: nil, mutated: "W.hdd/top.hds", regions: [0..<64, 64..<192]),
        ]
    }()

    static let target = FuzzTarget(
        name: "expanding-disk", maximumSize: 2048,
        words: [0, 1, 2, 128, 2048, 131_072, 0x312E_3276, 0x746F_6E59, UInt64(UInt32.max)],
        tokens: ["WithoutFreeSpace", "WithouFreSpacExt", "<Shot>", "<TopGUID>", "<!DOCTYPE", "Plain", "Compressed"].map
        {
            Array($0.utf8)
        },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let made = built[input.choice(built.count)]
        var files = made.files
        guard var file = files[made.mutated] else { return }
        input.patch(&file, regions: made.regions)
        files[made.mutated] = file
        FuzzFiles.survey(files, chosen: made.chosen)
    }

    static func program(built index: Int, _ patches: [(Int, Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: built[index].regions.count, offset: offset, bytes)
        }
        return program.bytes
    }

    static var seeds: [FuzzSeed] {
        let xml = built[1].files["W.hdd/DiskDescriptor.xml"] ?? []
        let size = FuzzFiles.offset(after: "<Disk_size>", in: xml)
        let block = FuzzFiles.offset(after: "<Blocksize>", in: xml)
        return [
            FuzzSeed("alone", program(built: 0, [])),
            FuzzSeed("chain-xml", program(built: 1, [])),
            FuzzSeed("chain-top", program(built: 2, [])),
            FuzzSeed("open", program(built: 0, [(0, 44, [0x59, 0x6E, 0x6F, 0x74])])),
            FuzzSeed("chain-xml-signed", program(built: 1, [(0, size, Array("+".utf8)), (0, block, Array("+".utf8))])),
        ]
    }
}

// A VMX file or a config.plist beside a small Windows disk: the settings' bytes mutated.
enum MachineBundleFuzz {
    static let disk = [UInt8](SyntheticDisk.windowsDisk())
    static let linux = [UInt8](SyntheticDisk.linuxDisk(size: 2 << 20))
    static let mac = [UInt8](SyntheticDisk.macOSDisk())
    static let asif = Array("shdw".utf8) + [UInt8](repeating: 0, count: 4092)

    struct Built {
        var files: [String: [UInt8]]
        var mutated: String
    }

    static let built: [Built] = {
        let vmx = [UInt8](
            ImportFixtures.vmx(disks: [ImportFixtures.VMXDisk("nvme0:0", "disk.img")], checkpoint: nil))
        let encrypted = [UInt8](ImportFixtures.vmx(encrypted: true))
        let plist =
            (try? ImportFixtures.machinePlist(drives: [ImportFixtures.PlistDrive("disk.img")])).map {
                [UInt8]($0)
            } ?? []
        let binary =
            (try? ImportFixtures.machinePlist(drives: [ImportFixtures.PlistDrive("disk.img")], binary: true))
            .map { [UInt8]($0) } ?? []
        func apple(_ data: Data?) -> [UInt8] { data.map { [UInt8]($0) } ?? [] }
        let macPlist = apple(try? ImportFixtures.applePlist())
        let linuxPlist = apple(
            try? ImportFixtures.applePlist(
                system: "Linux",
                drives: [.init("disk.img", nvme: true), .init("installer.img", readOnly: true), .init(nil)],
                macAddress: "52:54:00:12:34:56"))
        let leaving = apple(try? ImportFixtures.applePlist(auxiliaryStorage: "../AuxiliaryStorage"))
        let asifPlist = apple(try? ImportFixtures.applePlist(system: "Linux", drives: [.init("disk.asif")]))
        let platform: [String: [UInt8]] = [
            "HardwareModel": Array("model".utf8), "MachineIdentifier": Array("identifier".utf8),
            "AuxiliaryStorage": [UInt8](repeating: 1, count: 1024),
        ]
        let disks = [UInt8](
            ImportFixtures.vmx(
                disks: [ImportFixtures.VMXDisk("nvme0:0", "disk.img"), ImportFixtures.VMXDisk("nvme0:1", "data.img")],
                macAddress: "00:50:56:00:00:01", generatedMACAddress: "00:0c:29:3e:4f:51"))
        // The first four are the seeds' as they were; new layouts come after them (ADR-0103 point 7 as ADR-0147 amends
        // it).
        return [
            Built(files: ["W.vmx": vmx, "disk.img": disk], mutated: "W.vmx"),
            Built(files: ["W.vmx": encrypted, "disk.img": disk], mutated: "W.vmx"),
            Built(files: ["config.plist": plist, "Data/disk.img": disk], mutated: "config.plist"),
            Built(files: ["config.plist": binary, "Data/disk.img": disk], mutated: "config.plist"),
            Built(
                files: [
                    "config.plist": macPlist, "Data/disk.img": mac,
                    "Data/AuxiliaryStorage": [UInt8](repeating: 1, count: 1024),
                ],
                mutated: "config.plist"),
            Built(
                files: ["config.plist": linuxPlist, "Data/disk.img": linux, "Data/installer.img": linux],
                mutated: "config.plist"),
            Built(files: ["config.plist": leaving, "Data/disk.img": mac], mutated: "config.plist"),
            Built(files: platform.merging(["Disk.img": mac]) { $1 }, mutated: "HardwareModel"),
            Built(files: ["L.vmx": disks, "disk.img": linux, "data.img": linux], mutated: "L.vmx"),
            Built(
                files: ["config.plist": linuxPlist, "Data/disk.img": linux, "Data/vmstate": [0]],
                mutated: "config.plist"),
            Built(
                files: platform.merging(["Disk.img": mac, "SaveFile.vzvmsave": [0]]) { $1 },
                mutated: "MachineIdentifier"),
            Built(
                files: ["config.plist": linuxPlist, "Data/disk.img": linux, "Data/disk.img.current.asif": asif],
                mutated: "config.plist"),
            Built(files: ["config.plist": asifPlist, "Data/disk.asif": asif], mutated: "Data/disk.asif"),
            Built(
                files: ["Disk.img": linux, "data-1.img": linux, "data-2.raw": [UInt8](repeating: 0, count: 1 << 20)],
                mutated: "data-2.raw"),
        ]
    }()

    static let target = FuzzTarget(
        name: "machine-bundle", maximumSize: 2048,
        tokens: [
            "uuid.bios", "fileName", "present", "|22", "-uuid", "<key>Drive</key>", "bplist00", "ethernet0.address",
            "<key>Backend</key>", "<string>Apple</string>", "<key>OperatingSystem</key>", "<key>MacPlatform</key>",
            "<key>AuxiliaryStoragePath</key>", "<key>ReadOnly</key>", "<key>Nvme</key>", "<key>MacAddress</key>",
            "shdw",
        ].map {
            Array($0.utf8)
        },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let made = built[input.choice(built.count)]
        var files = made.files
        guard var file = files[made.mutated] else { return }
        input.patch(&file, regions: [0..<file.count])
        files[made.mutated] = file
        FuzzFiles.survey(files, chosen: nil)
    }

    static func program(built index: Int, _ patches: [(Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(index, of: built.count)
        for (offset, bytes) in patches {
            program.patch(region: 0, of: 1, offset: offset, bytes)
        }
        return program.bytes
    }

    static var seeds: [FuzzSeed] {
        let other = built[8].files["L.vmx"] ?? []
        let memory = FuzzFiles.offset(after: "memsize = \"", in: other)
        let address = FuzzFiles.offset(after: "ethernet0.address = \"", in: other)
        return [
            FuzzSeed("vmx", program(built: 0, [])),
            FuzzSeed("vmx-encrypted", program(built: 1, [])),
            FuzzSeed("plist-xml", program(built: 2, [])),
            FuzzSeed("plist-binary", program(built: 3, [])),
            FuzzSeed("apple-macos", program(built: 4, [])),
            FuzzSeed("apple-linux-drives", program(built: 5, [])),
            FuzzSeed("apple-auxiliary-outside", program(built: 6, [])),
            FuzzSeed("vm-bundle", program(built: 7, [])),
            FuzzSeed("vmx-other-disks", program(built: 8, [])),
            FuzzSeed("apple-vmstate", program(built: 9, [])),
            FuzzSeed("vm-bundle-saved", program(built: 10, [])),
            FuzzSeed("layer-beside-raw", program(built: 11, [])),
            FuzzSeed("asif-from-settings", program(built: 12, [])),
            FuzzSeed("loose-other-disks", program(built: 13, [])),
            FuzzSeed("vmx-signed-numbers", program(built: 8, [(memory, Array("+".utf8)), (address, Array("+".utf8))])),
        ]
    }
}

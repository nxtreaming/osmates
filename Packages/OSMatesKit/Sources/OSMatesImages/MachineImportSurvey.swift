import Darwin
import Foundation
import OSMatesDomain

// The handed files by their entries, which a reader opens by name and never by path (ADR-0117). `folder` is the
// chosen folder's absolute path, or the chosen file's folder's, which only resolves absolute parent hints.
final class NamedFiles {
    let folder: String?
    let sourceName: String
    let chosen: String?
    let entries: [String]
    private let inputs: [String: ImageInput]
    // What the grain directories and block tables of the disks opened by name may still take: a descriptor can name one
    // file many times.
    private var tableBytesLeft: Int

    static let largestTables = 256 << 20

    init(
        folder: String?, sourceName: String, chosen: String?, entries: [String], inputs: [String: ImageInput],
        largestTables: Int = largestTables
    ) {
        self.folder = folder
        self.sourceName = sourceName
        self.chosen = chosen
        self.entries = entries
        self.inputs = inputs
        tableBytesLeft = largestTables
    }

    func has(_ name: String) -> Bool { inputs[name] != nil }

    func input(_ name: String) -> ImageInput? { inputs[name] }

    func holds(tableBytes: Int) -> Bool {
        guard tableBytes <= tableBytesLeft else { return false }
        tableBytesLeft -= tableBytes
        return true
    }

    var handed: [String] { inputs.keys.sorted() }

    // A name another file gives: relative to that file's folder, or absolute under the chosen folder. Nil for one
    // outside it.
    func resolve(_ reference: String, from referrer: String) -> String? {
        var components: [String]
        if reference.hasPrefix("/") {
            guard let folder, reference.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") else { return nil }
            components = reference.dropFirst(folder.count).split(separator: "/").map(String.init)
        } else {
            let base = referrer.split(separator: "/").dropLast().map(String.init)
            components = base + reference.split(separator: "/").map(String.init)
        }
        var resolved: [String] = []
        for component in components {
            switch component {
            case "", ".": continue
            case "..":
                guard !resolved.isEmpty else { return nil }
                resolved.removeLast()
            default: resolved.append(component)
            }
        }
        return resolved.isEmpty ? nil : resolved.joined(separator: "/")
    }

    // The first handed file another process holds a lock on, as Virtualization.framework holds a running machine's
    // disk (ADR-0124's probe, ADR-0147 point 6).
    func lockedFile() -> String? {
        handed.first { name in inputs[name].map { Self.isLocked($0.descriptor) } == true }
    }

    // F_GETLK meets any other process's flock, fcntl or OFD lock, QEMU's shared byte locks too, and takes none.
    static func isLocked(_ descriptor: Int32) -> Bool {
        var asked = Darwin.flock()
        asked.l_type = Int16(F_WRLCK)
        asked.l_whence = Int16(SEEK_SET)
        if fcntl(descriptor, F_GETLK, &asked) == 0 {
            return asked.l_type != Int16(F_UNLCK)
        }
        // A file system without F_GETLK.
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        flock(descriptor, LOCK_UN)
        return false
    }
}

// What an import finds in another app's machine, from the handed files alone (ADR-0117, ADR-0147): the layout and the
// chosen file decide the disks, their chains and states whether they can come in, and the boot disk's check which
// system it is.
enum MachineImportSurveyor {
    // A disk the conversion reads: one OSMates reads, or an ASIF image that diskutil converts.
    enum Source {
        case disk(any VirtualDisk)
        case asif(ImageInput)
    }

    struct Found {
        var survey: ImportSurvey
        var disk: Source
        // In the survey's order of its other disks.
        var others: [Source]
        var platform: MacPlatformSource?
    }

    private struct Candidate {
        var name: String
        var controller: ImportController?
    }

    // A VM.bundle's names, as Apple's sample writes them (ADR-0147 point 4).
    static let hardwareModel = "HardwareModel"
    static let machineIdentifier = "MachineIdentifier"
    static let auxiliaryStorage = "AuxiliaryStorage"
    static let bundleDisk = "Disk.img"

    static func survey(_ files: NamedFiles, macPlatform: MacPlatformFiles.Check = MacPlatformFiles.check)
        throws(ImportProblem) -> Found
    {
        let entries = files.entries
        if let open = entries.first(where: { $0.split(separator: "/").contains { $0.hasSuffix(".lck") } }) {
            throw .stillOpen(file: open)
        }
        if let locked = files.lockedFile() { throw .stillOpen(file: locked) }
        let chosen = files.chosen
        let topLevel = entries.filter { !$0.contains("/") && files.has($0) }
        var vmxNames = topLevel.filter { $0.lowercased().hasSuffix(".vmx") }
        if let chosen, chosen.lowercased().hasSuffix(".vmx") {
            vmxNames = [chosen]
        }
        guard vmxNames.count <= 1 else { throw .severalMachines }
        let vmx = try vmxNames.first.map { name throws(ImportProblem) in try VMXFile(read(name, files, .vmxFile)) }
        let plist =
            files.has(MachinePlist.fileName)
            ? try MachinePlist(read(MachinePlist.fileName, files, .settingsPlist)) : nil
        if vmx != nil, plist != nil { throw .severalMachines }
        let isVMBundle =
            vmx == nil && plist == nil
            && [hardwareModel, machineIdentifier, auxiliaryStorage].allSatisfy(files.has)
        if let vmx {
            if let state = vmx.checkpointState, files.resolve(state, from: vmxNames[0]).map(entries.contains) == true {
                throw .suspended
            }
        }
        // Virtualization.framework restores a saved state only on the Mac that wrote it.
        let saved = entries.contains(where: ImportSurvey.isSavedState)
        if saved || plist?.isApple == true && entries.contains("Data/vmstate") { throw .suspended }
        if plist?.bootsKernel == true { throw .unsupported(.kernelBoot) }

        let layout: ImportLayout
        var candidates: [Candidate] = []
        // The settings name the disks in their order, the machine's first.
        var ordered = false
        let chosenDisk = chosen.flatMap { name -> String? in
            let lower = name.lowercased()
            return lower.hasSuffix(".vmx") || name == MachinePlist.fileName ? nil : name
        }
        if let plist {
            layout = .machinePlist
            ordered = true
            candidates = plist.drives.filter(\.isDisk).compactMap { drive in
                drive.imageName.map { Candidate(name: "Data/\($0)", controller: drive.controller) }
            }
        } else if let vmx, let name = vmxNames.first {
            layout = .vmx
            if vmx.namesDevices {
                ordered = true
                candidates = vmx.disks.compactMap { disk in
                    files.resolve(disk.file, from: name).map { Candidate(name: $0, controller: disk.controller) }
                }
            } else {
                candidates = try vmdkLeaves(files).map { Candidate(name: $0, controller: nil) }
            }
        } else if !hddFolders(files).isEmpty {
            layout = .hddFolder
            candidates = hddFolders(files).map { Candidate(name: $0, controller: nil) }
        } else if isVMBundle {
            layout = .vmBundle
            ordered = files.has(bundleDisk)
            let disks = try looseDisks(files).filter { $0 != bundleDisk }
            candidates = ((ordered ? [bundleDisk] : []) + disks).map { Candidate(name: $0, controller: nil) }
        } else {
            layout = .disk
            candidates = try looseDisks(files).map { Candidate(name: $0, controller: nil) }
        }
        if let chosenDisk {
            let controller = candidates.first { $0.name == chosenDisk }?.controller
            candidates = [Candidate(name: chosenDisk, controller: controller)]
            ordered = true
        }
        // The current state of a disk with layers is in them, which nothing here reads as blocks (ADR-0147 point 6).
        for candidate in candidates where hasLayers(candidate.name, entries) {
            throw .unsupported(.layeredImage)
        }

        // An ASIF disk is read only once converted: its settings say its system (ADR-0147 point 1).
        let settingsSystem: GuestOperatingSystem? = isVMBundle ? .macOS : plist?.operatingSystem
        var root: (index: Int, source: Source, boot: ImportedBoot?)?
        var firstProblem: ImportProblem?
        for (index, candidate) in candidates.enumerated() {
            do throws(ImportProblem) {
                let (source, _) = try open(candidate.name, files)
                let boot: ImportedBoot?
                switch source {
                case .disk(let disk):
                    let encrypted = (disk as? VMDKDisk)?.encrypted == true
                    boot = try detect(disk, encrypted: encrypted, name: candidate.name)
                case .asif:
                    guard settingsSystem != nil else { throw .unsupported(.asifAlone) }
                    boot = nil
                }
                // The settings' first disk that starts a system is the machine's; among loose disks only one may.
                guard root == nil else { throw .severalSystemDisks }
                root = (index, source, boot)
                if ordered { break }
            } catch {
                if error == .severalSystemDisks { throw error }
                if firstProblem == nil, !Self.isNothingStarts(error) { firstProblem = error }
            }
        }
        guard let root else {
            if let firstProblem { throw firstProblem }
            throw .nothingStarts(file: candidates.count == 1 ? candidates[0].name : nil)
        }
        let system = root.boot?.system ?? settingsSystem ?? .linux
        let others = chosenDisk == nil ? candidates.enumerated().filter { $0.offset != root.index }.map(\.element) : []
        return try survey(
            files, layout: layout, vmx: vmx, plist: plist, root: candidates[root.index], source: root.source,
            boot: root.boot, system: system, others: others, macPlatform: macPlatform)
    }

    private static func isNothingStarts(_ problem: ImportProblem) -> Bool {
        if case .nothingStarts = problem { true } else { false }
    }

    // `<entry>.<name>.asif` beside the entry.
    static func hasLayers(_ entry: String, _ entries: [String]) -> Bool {
        let prefix = entry + "."
        return entries.contains { $0.count > prefix.count + 5 && $0.hasPrefix(prefix) && $0.hasSuffix(".asif") }
    }

    private static func detect(_ disk: any VirtualDisk, encrypted: Bool, name: String) throws(ImportProblem)
        -> ImportedBoot
    {
        let read: EFIBootCheck.Read = { offset, count in try disk.read(at: offset, count: count) }
        do throws(ImportProblem) {
            return try ImportBootCheck.detect(size: disk.size, read: read, file: name)
        } catch {
            // A VMDK whose descriptor carries keys is read only when its data starts Windows (ADR-0117 point 6).
            if encrypted { throw .encrypted }
            throw error
        }
    }

    private static func survey(
        _ files: NamedFiles, layout: ImportLayout, vmx: VMXFile?, plist: MachinePlist?, root: Candidate,
        source: Source, boot: ImportedBoot?, system: GuestOperatingSystem, others: [Candidate],
        macPlatform: MacPlatformFiles.Check
    ) throws(ImportProblem) -> Found {
        var savedStates = 0
        var snapshots = 0
        let disk: ImportedDisk
        switch source {
        case .disk(let reader):
            let found = try imported(reader, name: root.name, controller: root.controller)
            disk = found.disk
            snapshots = found.snapshots
            savedStates = found.savedStates
        case .asif(let input):
            disk = asif(input, name: root.name, controller: root.controller)
        }
        savedStates += files.entries.count { $0.lowercased().hasSuffix(".vmsn") }

        // The settings' other disks, or, from a folder whose settings name none, its other disk files; never beside a
        // chosen disk. Each comes along whatever it holds; one that does not read, or past 15, stays behind
        // (ADR-0147 point 7).
        var otherDisks: [ImportedDisk] = []
        var otherSources: [Source] = []
        var unread: [String] = []
        for other in others {
            guard otherDisks.count < ImportSurvey.mostOtherDisks else {
                unread.append(other.name)
                continue
            }
            do throws(ImportProblem) {
                let (source, _) = try open(other.name, files)
                switch source {
                case .disk(let reader):
                    otherDisks.append(try imported(reader, name: other.name, controller: other.controller).disk)
                case .asif(let input):
                    otherDisks.append(asif(input, name: other.name, controller: other.controller))
                }
                otherSources.append(source)
            } catch {
                unread.append(other.name)
            }
        }

        var platform: MacPlatformSource?
        var digest: String?
        if system == .macOS {
            let found = try macPlatformSource(files, layout: layout, plist: plist)
            digest = try macPlatform(found)
            platform = found
        }
        var systemUUID: UUID?
        var origin: UUIDOrigin?
        if system == .windows {
            if let uuid = vmx?.systemUUID {
                (systemUUID, origin) = (uuid, .vmx)
            } else if let plist, !plist.uuidOverridden, let uuid = plist.systemUUID {
                (systemUUID, origin) = (uuid, .settingsPlist)
            }
        }
        let hasTPM =
            vmx?.hasTPM == true || plist?.hasTPM == true
            || files.entries.contains { $0.lowercased().hasPrefix("data/tpm") }
        var leftBehind: [LeftBehind] = []
        switch system {
        case .windows: leftBehind += [.tpm(known: hasTPM), .firmwareVariables]
        case .linux: leftBehind += (hasTPM ? [.tpm(known: true)] : []) + [.firmwareVariables]
        case .macOS, .freeBSD: break
        }
        if snapshots > 0 { leftBehind.append(.snapshots(snapshots)) }
        if savedStates > 0 { leftBehind.append(.savedStates(savedStates)) }
        if !unread.isEmpty { leftBehind.append(.otherDisks(Array(unread.prefix(ImportSurvey.maximumOtherDisks)))) }
        leftBehind += [.guestTools, .appSettings]
        let base = (files.sourceName as NSString).deletingPathExtension
        return Found(
            survey: ImportSurvey(
                layout: layout, system: system, sourceName: files.sourceName,
                suggestedName: ImportSurvey.name(from: vmx?.displayName ?? plist?.name ?? base, system: system),
                disk: disk, otherDisks: otherDisks, systemUUID: systemUUID, uuidOrigin: origin,
                macAddress: system == .linux ? vmx?.macAddress ?? plist?.macAddress : nil, platformDigest: digest,
                cpuCount: vmx?.cpuCount ?? plist?.cpuCount, memorySize: vmx?.memorySize ?? plist?.memorySize,
                settingsEncrypted: vmx?.isEncrypted == true, boot: boot, savedStates: savedStates,
                leftBehind: leftBehind),
            disk: source, others: otherSources, platform: platform)
    }

    // A disk's sizes, and its snapshots and saved states below its current state.
    private static func imported(_ disk: any VirtualDisk, name: String, controller: ImportController?)
        throws(ImportProblem) -> (disk: ImportedDisk, snapshots: Int, savedStates: Int)
    {
        let format: ImportFormat
        var snapshots = 0
        var savedStates = 0
        var sparseOnly = true
        switch disk {
        case let vmdk as VMDKDisk:
            format = vmdk.format
            snapshots = vmdk.snapshotsBelow
            sparseOnly = vmdk.sparseOnly
        case let expanding as ExpandingDisk:
            format = expanding.format
            snapshots = expanding.snapshotsBelow
            sparseOnly = expanding.sparseOnly
        case let qcow2 as QCOW2Reader:
            format = .qcow2
            do {
                let found = try qcow2.snapshots()
                snapshots = found.count
                savedStates = found.withState
            } catch {
                throw .malformed(.qcow2Image)
            }
        default:
            format = .raw
            sparseOnly = false
        }
        let estimate: UInt64
        do {
            estimate = try disk.allocatedBytes()
        } catch let problem as ImportProblem {
            throw problem
        } catch {
            throw .malformed(.survey)
        }
        return (
            ImportedDisk(
                format: format, file: name, snapshotsBelow: snapshots, virtualSize: disk.size,
                estimate: min(estimate, disk.size), sparseOnly: sparseOnly, controller: controller),
            snapshots, savedStates
        )
    }

    // Its file's size until the conversion gives its disk's.
    private static func asif(_ input: ImageInput, name: String, controller: ImportController?) -> ImportedDisk {
        ImportedDisk(
            format: .asif, file: name, snapshotsBelow: 0, virtualSize: nil, estimate: input.size, sparseOnly: true,
            controller: controller)
    }

    // Apple's VM.bundle names, or an Apple-backend config.plist's MacPlatform and AuxiliaryStoragePath; nothing else
    // holds what a macOS machine starts from in a layout OSMates reads (ADR-0147 point 4).
    private static func macPlatformSource(_ files: NamedFiles, layout: ImportLayout, plist: MachinePlist?)
        throws(ImportProblem) -> MacPlatformSource
    {
        switch layout {
        case .vmBundle:
            guard let auxiliary = files.input(auxiliaryStorage) else { throw .macOSFilesMissing }
            return MacPlatformSource(
                hardwareModel: try platformFile(hardwareModel, files, largest: MacPlatformSource.largestModel),
                machineIdentifier: try platformFile(
                    machineIdentifier, files, largest: MacPlatformSource.largestIdentifier),
                auxiliaryStorageName: auxiliaryStorage, auxiliaryStorage: auxiliary)
        case .machinePlist:
            guard let plist, plist.isApple, let model = plist.hardwareModel, let identifier = plist.machineIdentifier,
                let name = plist.auxiliaryStorage, let auxiliary = files.input(name)
            else { throw .macOSFilesMissing }
            return MacPlatformSource(
                hardwareModel: model, machineIdentifier: identifier, auxiliaryStorageName: name,
                auxiliaryStorage: auxiliary)
        case .vmx, .hddFolder, .disk:
            throw .macOSFilesMissing
        }
    }

    private static func platformFile(_ name: String, _ files: NamedFiles, largest: Int) throws(ImportProblem) -> Data {
        guard let input = files.input(name) else { throw .macOSFilesMissing }
        guard input.size <= UInt64(largest) else { throw .malformed(.macPlatform) }
        do {
            return try input.read(at: 0, count: Int(input.size))
        } catch {
            throw .malformed(.macPlatform)
        }
    }

    // The disk an entry names: a VMDK chain, a .hdd folder's chain, a qcow2 image, an expanding image alone, RAW, or
    // an ASIF image to convert, told by content.
    static func open(_ name: String, _ files: NamedFiles) throws(ImportProblem) -> (Source, ImportFormat) {
        if (name as NSString).lastPathComponent == DiskDescriptorXML.fileName {
            let descriptor = try DiskDescriptorXML(read(name, files, .diskDescriptor))
            guard !descriptor.encrypted else { throw .encrypted }
            let disk = try ExpandingDisk(descriptor, folder: folder(of: name), files: files)
            if let open = disk.openImage { throw .stillOpen(file: open) }
            return (.disk(disk), disk.format)
        }
        guard let input = files.input(name) else { throw .missingFile(name) }
        let head: Data
        let tail: Data
        do {
            head = try input.read(at: 0, count: DiskImageFormat.headLength)
            tail =
                input.size >= UInt64(DiskImageFormat.tailLength)
                ? try input.read(at: input.size - UInt64(DiskImageFormat.tailLength), count: DiskImageFormat.tailLength)
                : Data()
        } catch {
            throw .malformed(.survey)
        }
        if VMDKSparseExtent.isSparse(head) || VMDKDescriptor.isDescriptor(head) && input.size <= UInt64(head.count) {
            let disk = try VMDKDisk(top: name, files: files)
            if let open = disk.openExtent { throw .stillOpen(file: open) }
            return (.disk(disk), disk.format)
        }
        if ExpandingImage.isExpanding(head) {
            let image = try ExpandingImage(input, name: name)
            guard files.holds(tableBytes: image.tableBytes) else { throw .malformed(.bat) }
            if image.isOpen { throw .stillOpen(file: name) }
            let disk = ExpandingDisk(single: image)
            return (.disk(disk), disk.format)
        }
        let format: DiskImageFormat?
        do throws(DiskImageProblem) {
            format = try DiskImageFormat.identify(head: head, tail: tail)
        } catch {
            throw problem(error)
        }
        switch format {
        case .qcow2?:
            let reader: QCOW2Reader
            do {
                reader = try QCOW2Reader(input)
            } catch ImageError.unsupportedImage(let problem) {
                throw Self.problem(problem)
            } catch {
                throw .malformed(.qcow2Image)
            }
            guard files.holds(tableBytes: reader.tableBytes) else { throw .malformed(.qcow2Image) }
            return (.disk(reader), .qcow2)
        case .asif?:
            guard input.size <= SparseFileWriter.largestDisk else { throw .tooLarge(input.size) }
            return (.asif(input), .asif)
        case .xz?: throw .unsupported(.xz)
        case .raw?, nil:
            if head.starts(with: Array("conectix".utf8)) { throw .unsupported(.vhd) }
            if head.count >= 68, head[64..<68].elementsEqual([0x7F, 0x10, 0xDA, 0xBE]) { throw .unsupported(.vdi) }
            return (.disk(try RawDisk(input)), .raw)
        }
    }

    private static func problem(_ problem: DiskImageProblem) -> ImportProblem {
        switch problem {
        case .vhd: .unsupported(.vhd)
        case .vhdx: .unsupported(.vhdx)
        case .gzip, .zstd, .bzip2: .unsupported(.gzip)
        case .qcow2Version: .unsupported(.qcow2Version)
        case .qcow2BackingFile: .unsupported(.qcow2BackingFile)
        case .qcow2ExternalDataFile: .unsupported(.qcow2ExternalDataFile)
        case .qcow2Zstd: .unsupported(.qcow2Zstd)
        case .qcow2Features: .unsupported(.qcow2Features)
        case .qcow2Encrypted, .encryptedAppleImage: .encrypted
        case .tooLarge(let size): .tooLarge(size)
        case .udif, .installerDisc: .nothingStarts(file: nil)
        default: .malformed(.qcow2Image)
        }
    }

    // The DiskDescriptor.xml of each .hdd folder, at the top or one level down.
    private static func hddFolders(_ files: NamedFiles) -> [String] {
        files.entries.filter { ($0 as NSString).lastPathComponent == DiskDescriptorXML.fileName && files.has($0) }
    }

    private static func folder(of entry: String) -> String {
        entry.split(separator: "/").dropLast().joined(separator: "/")
    }

    private static let diskSuffixes = [".vmdk", ".qcow2", ".img", ".raw", ".hds", ".hdd", ".asif"]

    // Without settings: VMDK chain tops, and qcow2, RAW, ASIF and expanding images, by name, at the top and in Data/;
    // an ASIF image named after another file is a layer of it.
    private static func looseDisks(_ files: NamedFiles) throws(ImportProblem) -> [String] {
        let leaves = try vmdkLeaves(files)
        let others = files.handed.filter { name in
            let lower = name.lowercased()
            let place = folder(of: name)
            guard place.isEmpty || place == "Data", !lower.hasSuffix(".vmdk"),
                diskSuffixes.contains(where: { lower.hasSuffix($0) })
            else { return false }
            return !(lower.hasSuffix(".asif") && files.entries.contains { $0 != name && name.hasPrefix($0 + ".") })
        }
        return leaves + others
    }

    // The VMDK files no other VMDK names as an extent or a parent: each a chain's top. Two tops over one base are a
    // branch.
    private static func vmdkLeaves(_ files: NamedFiles) throws(ImportProblem) -> [String] {
        let vmdks = files.handed.filter { $0.lowercased().hasSuffix(".vmdk") }
        var referenced: Set<String> = []
        var parents: [String: String] = [:]
        for name in vmdks {
            guard let input = files.input(name), let descriptor = Self.vmdkDescriptor(of: name, input) else { continue }
            for extent in descriptor.extents {
                if let file = extent.file, let resolved = files.resolve(file, from: name), resolved != name {
                    referenced.insert(resolved)
                }
            }
            if let hint = descriptor.parentHint, let parent = files.resolve(hint, from: name) {
                referenced.insert(parent)
                parents[name] = parent
            }
        }
        // Sparse extents of split disks carry no descriptor and are named by one; a monolithic sparse file, a base or
        // a delta, names its parent in the descriptor it embeds.
        let leaves = vmdks.filter { !referenced.contains($0) }
        var bases: Set<String> = []
        for leaf in leaves {
            var base = leaf
            var steps = 0
            while let parent = parents[base], steps < VMDKDisk.deepestChain {
                base = parent
                steps += 1
            }
            guard bases.insert(base).inserted else { throw .branchingSnapshots }
        }
        return leaves
    }

    // A descriptor file's, or the one a monolithic sparse file embeds; nil for anything else.
    private static func vmdkDescriptor(of name: String, _ input: ImageInput) -> VMDKDescriptor? {
        guard let head = try? input.read(at: 0, count: Int(min(input.size, 4))) else { return nil }
        let text: Data?
        if VMDKSparseExtent.isSparse(head) {
            text = (try? VMDKSparseExtent(input, name: name).descriptor()) ?? nil
        } else if input.size <= UInt64(VMDKDescriptor.largestDescriptor) {
            text = try? input.read(at: 0, count: Int(input.size))
        } else {
            text = nil
        }
        guard let text, VMDKDescriptor.isDescriptor(text) else { return nil }
        return try? VMDKDescriptor(text)
    }

    private static func read(_ name: String, _ files: NamedFiles, _ detail: ImportDetail) throws(ImportProblem)
        -> Data
    {
        guard let input = files.input(name) else { throw .missingFile(name) }
        guard input.size <= UInt64(1 << 20) else { throw .malformed(detail) }
        do {
            return try input.read(at: 0, count: Int(input.size))
        } catch {
            throw .malformed(detail)
        }
    }
}

extension ExpandingDisk {
    // An expanding image without a descriptor, as qemu-img writes one.
    convenience init(single image: ExpandingImage) {
        self.init(layers: [.expanding(image)], size: image.size)
    }
}

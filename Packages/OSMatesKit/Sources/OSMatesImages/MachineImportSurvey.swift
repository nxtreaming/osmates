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

    init(folder: String?, sourceName: String, chosen: String?, entries: [String], inputs: [String: ImageInput]) {
        self.folder = folder
        self.sourceName = sourceName
        self.chosen = chosen
        self.entries = entries
        self.inputs = inputs
    }

    func has(_ name: String) -> Bool { inputs[name] != nil }

    func input(_ name: String) -> ImageInput? { inputs[name] }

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
}

// What an import finds in another app's machine, from the handed files alone (ADR-0117): the layout and the chosen
// file decide the disk, its chain and state decide whether it can come in, and its boot check whether it is Windows
// for Arm.
enum MachineImportSurveyor {
    struct Found {
        var survey: ImportSurvey
        var disk: any VirtualDisk
    }

    private struct Candidate {
        var name: String
        var controller: ImportController?
        // Named by the settings, so that it is listed as staying behind when not imported.
        var named: Bool
    }

    static func survey(_ files: NamedFiles) throws(ImportProblem) -> Found {
        let entries = files.entries
        if let open = entries.first(where: { $0.split(separator: "/").contains { $0.hasSuffix(".lck") } }) {
            throw .stillOpen(file: open)
        }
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
        if let vmx {
            if let state = vmx.checkpointState, files.resolve(state, from: vmxNames[0]).map(entries.contains) == true {
                throw .suspended
            }
        }
        if entries.contains(where: { $0.lowercased().hasSuffix(".vmss") }) { throw .suspended }

        let layout: ImportLayout
        var candidates: [Candidate] = []
        let chosenDisk = chosen.flatMap { name -> String? in
            let lower = name.lowercased()
            return lower.hasSuffix(".vmx") || name == MachinePlist.fileName ? nil : name
        }
        if let plist {
            layout = .machinePlist
            candidates = plist.drives.filter(\.isDisk).map {
                Candidate(name: "Data/\($0.imageName)", controller: $0.controller, named: true)
            }
        } else if let vmx, let name = vmxNames.first {
            layout = .vmx
            if vmx.namesDevices {
                candidates = vmx.disks.compactMap { disk in
                    files.resolve(disk.file, from: name).map {
                        Candidate(name: $0, controller: disk.controller, named: true)
                    }
                }
            } else {
                candidates = try vmdkLeaves(files).map { Candidate(name: $0, controller: nil, named: false) }
            }
        } else if !hddFolders(files).isEmpty {
            layout = .hddFolder
            candidates = hddFolders(files).map { Candidate(name: $0, controller: nil, named: false) }
        } else {
            layout = .disk
            candidates = try looseDisks(files).map { Candidate(name: $0, controller: nil, named: false) }
        }
        if let chosenDisk {
            let controller = candidates.first { $0.name == chosenDisk }?.controller
            candidates = [Candidate(name: chosenDisk, controller: controller, named: false)]
        }

        var opened: [(Candidate, any VirtualDisk, WindowsBoot)] = []
        var firstProblem: ImportProblem?
        var linuxHint: (ImportProblem.NotWindowsHint, String)?
        for candidate in candidates {
            do throws(ImportProblem) {
                let (disk, format) = try open(candidate.name, files)
                let boot = try windowsBoot(of: disk, format: format, name: candidate.name, hint: &linuxHint)
                opened.append((candidate, disk, boot))
                // The settings' first Windows disk is the machine's.
                if layout != .disk || chosenDisk != nil { break }
            } catch {
                switch error {
                case .notWindows: break
                default: firstProblem = firstProblem ?? error
                }
            }
        }
        guard let first = opened.first else {
            if let firstProblem { throw firstProblem }
            throw .notWindows(linuxHint?.0, file: linuxHint?.1)
        }
        guard opened.count == 1 else { throw .severalWindowsDisks }
        let (candidate, disk, boot) = first
        return Found(
            survey: try survey(
                files, layout: layout, vmx: vmx, plist: plist, candidate: candidate, disk: disk, boot: boot,
                others: candidates.filter { $0.named && $0.name != candidate.name }.map(\.name)),
            disk: disk)
    }

    private static func survey(
        _ files: NamedFiles, layout: ImportLayout, vmx: VMXFile?, plist: MachinePlist?, candidate: Candidate,
        disk: any VirtualDisk, boot: WindowsBoot, others: [String]
    ) throws(ImportProblem) -> ImportSurvey {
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
        savedStates += files.entries.count { $0.lowercased().hasSuffix(".vmsn") }
        let estimate: UInt64
        do {
            estimate = try disk.allocatedBytes()
        } catch let problem as ImportProblem {
            throw problem
        } catch {
            throw .malformed(.survey)
        }
        var systemUUID: UUID?
        var origin: UUIDOrigin?
        if let uuid = vmx?.systemUUID {
            (systemUUID, origin) = (uuid, .vmx)
        } else if let plist, !plist.uuidOverridden, let uuid = plist.systemUUID {
            (systemUUID, origin) = (uuid, .settingsPlist)
        }
        let hasTPM =
            vmx?.hasTPM == true || plist?.hasTPM == true
            || files.entries.contains { $0.lowercased().hasPrefix("data/tpm") }
        var leftBehind: [LeftBehind] = [.tpm(known: hasTPM), .firmwareVariables]
        if snapshots > 0 { leftBehind.append(.snapshots(snapshots)) }
        if savedStates > 0 { leftBehind.append(.savedStates(savedStates)) }
        if !others.isEmpty { leftBehind.append(.otherDisks(Array(others.prefix(ImportSurvey.maximumOtherDisks)))) }
        leftBehind += [.guestTools, .appSettings]
        let base = (files.sourceName as NSString).deletingPathExtension
        return ImportSurvey(
            layout: layout, sourceName: files.sourceName,
            suggestedName: MachineImportName.from(vmx?.displayName ?? plist?.name ?? base),
            disk: ImportedDisk(
                format: format, file: candidate.name, snapshotsBelow: snapshots, virtualSize: disk.size,
                estimate: min(estimate, disk.size), sparseOnly: sparseOnly, controller: candidate.controller),
            systemUUID: systemUUID, uuidOrigin: origin, cpuCount: vmx?.cpuCount ?? plist?.cpuCount,
            memorySize: vmx?.memorySize ?? plist?.memorySize, settingsEncrypted: vmx?.isEncrypted == true,
            boot: boot, savedStates: savedStates, leftBehind: leftBehind)
    }

    // The disk an entry names: a VMDK chain, a .hdd folder's chain, a qcow2 image, an expanding image alone or RAW,
    // told by content.
    static func open(_ name: String, _ files: NamedFiles) throws(ImportProblem) -> (any VirtualDisk, ImportFormat) {
        if (name as NSString).lastPathComponent == DiskDescriptorXML.fileName {
            let descriptor = try DiskDescriptorXML(read(name, files, .diskDescriptor))
            guard !descriptor.encrypted else { throw .encrypted }
            let disk = try ExpandingDisk(descriptor, folder: folder(of: name), files: files)
            if let open = disk.openImage { throw .stillOpen(file: open) }
            return (disk, disk.format)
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
            return (disk, disk.format)
        }
        if ExpandingImage.isExpanding(head) {
            let image = try ExpandingImage(input, name: name)
            if image.isOpen { throw .stillOpen(file: name) }
            let disk = ExpandingDisk(single: image)
            return (disk, disk.format)
        }
        let format: DiskImageFormat?
        do throws(DiskImageProblem) {
            format = try DiskImageFormat.identify(head: head, tail: tail)
        } catch {
            throw problem(error)
        }
        switch format {
        case .qcow2?:
            do {
                return (try QCOW2Reader(input), .qcow2)
            } catch ImageError.unsupportedImage(let problem) {
                throw Self.problem(problem)
            } catch {
                throw .malformed(.qcow2Image)
            }
        case .asif?: throw .unsupported(.asif)
        case .xz?: throw .unsupported(.xz)
        case .raw?, nil:
            if head.starts(with: Array("conectix".utf8)) { throw .unsupported(.vhd) }
            if head.count >= 68, head[64..<68].elementsEqual([0x7F, 0x10, 0xDA, 0xBE]) { throw .unsupported(.vdi) }
            return (try RawDisk(input), .raw)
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
        case .udif, .installerDisc: .notWindows(nil, file: nil)
        default: .malformed(.qcow2Image)
        }
    }

    // Windows Boot Manager for Arm, or why not; an arm64 loader without it gives notWindows its suggestion.
    private static func windowsBoot(
        of disk: any VirtualDisk, format: ImportFormat, name: String,
        hint: inout (ImportProblem.NotWindowsHint, String)?
    ) throws(ImportProblem) -> WindowsBoot {
        let read: EFIBootCheck.Read = { offset, count in try disk.read(at: offset, count: count) }
        do throws(DiskImageProblem) {
            return try EFIBootCheck.windowsBoot(size: disk.size, read: read)
        } catch {
            let encrypted = (disk as? VMDKDisk)?.encrypted == true
            if encrypted { throw .encrypted }
            if case .windowsForMachine(0x8664) = error { throw .x64Windows }
            if hint == nil, (try? EFIBootCheck.check(size: disk.size, read: read)) != nil {
                hint = (format.isLinuxImage ? .linux : .convertThenLinux, name)
            }
            throw .notWindows(nil, file: name)
        }
    }

    // The DiskDescriptor.xml of each .hdd folder, at the top or one level down.
    private static func hddFolders(_ files: NamedFiles) -> [String] {
        files.entries.filter { ($0 as NSString).lastPathComponent == DiskDescriptorXML.fileName && files.has($0) }
    }

    private static func folder(of entry: String) -> String {
        entry.split(separator: "/").dropLast().joined(separator: "/")
    }

    private static let diskSuffixes = [".vmdk", ".qcow2", ".img", ".raw", ".hds", ".hdd"]

    // Without settings: VMDK chain tops, and qcow2, RAW and expanding images, by name.
    private static func looseDisks(_ files: NamedFiles) throws(ImportProblem) -> [String] {
        let leaves = try vmdkLeaves(files)
        let others = files.handed.filter { name in
            let lower = name.lowercased()
            return !lower.hasSuffix(".vmdk") && diskSuffixes.contains { lower.hasSuffix($0) }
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

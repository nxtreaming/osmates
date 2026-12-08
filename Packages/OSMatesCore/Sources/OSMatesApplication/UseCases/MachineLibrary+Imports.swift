import Foundation
import OSMatesDomain

// Imports (ADR-0117).
extension MachineLibrary {
    // What the import child reads of another app's machine, before anything is recorded.
    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try refuseLibrarySource(source)
        try await gate.allowLaunch()
        return try await importing { try await importer.survey(source) }
    }

    // The OSMATES disc, into a file the client opened for writing: osmatesd never opens the person's path.
    public func writePreparationDisc(into file: FileHandle) async throws {
        try await gate.allowLaunch()
        try await storing { try await store.writeAgentDisc(into: file) }
    }

    // A file of a library machine or a staging bundle is cloned with `vm clone`, which has its own permission.
    private func refuseLibrarySource(_ source: HandedSource) throws {
        if source.files.contains(where: store.isInLibrary) {
            throw ServiceError.importRefused(.librarySource)
        }
    }

    // Read, identified and checked for room before anything is recorded, under the template of the system the survey
    // found. A Windows machine's identifier is the system UUID Windows saw, or the person's, or a new one; a Linux or
    // macOS machine's is new, as its identity is its MAC address or its machine identifier (ADR-0147 points 2 and 5). A
    // Keychain item a delete left under it goes first.
    func beginImport(_ request: MachineRequest, source: HandedSource?) async throws -> MachineCreation {
        guard let source else {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.installationFile, .machineRequired))
        }
        try refuseLibrarySource(source)
        try await gate.allowLaunch()
        let survey = try await importing { try await importer.survey(source) }
        guard let template = MachineTemplate.imported(for: survey.system) else {
            throw ServiceError.importRefused(.malformed(.survey))
        }
        var request = request
        request.image = template.id
        request.installationFileName = source.name
        request.volume = try await resolvedVolume(of: request)
        // The other app's name, numbered past the names in use with its host name (ADR-0235 point 6).
        let names =
            request.name.isEmpty && request.hostName == nil
            ? try await nameIndex().suggestion(for: survey.suggestedName, system: survey.system)
            : try await self.names(
                request.name.isEmpty ? survey.suggestedName : request.name, hostName: request.hostName,
                system: survey.system)
        request.name = names.name
        request.hostName = names.hostName
        let limits = ResourceLimits(of: template, host: host)
        if request.cpuCount == 0 {
            request.cpuCount = survey.importedCPUCount(default: template.defaults.cpuCount, within: limits.cpuCounts)
        }
        if request.memorySize == 0 {
            let memory =
                (survey.memorySize ?? template.defaults.memorySize) / ResourceLimits.mebibyte
                * ResourceLimits.mebibyte
            request.memorySize = Self.clamp(memory, to: limits.memorySizes)
        }
        request.diskSize = Self.diskSize(of: survey)
        try validate(request)
        let id = try Self.importedIdentifier(request.importIdentity ?? .keep, survey: survey)
        // One PC per library: only Windows' identifier is its identity (ADR-0147 point 5).
        if survey.system == .windows {
            // Reserved before the library is read, so that another import of the machine sees it at once.
            if let other = reservedIdentifiers[id] {
                throw ServiceError.importRefused(.identityInUse(machine: other))
            }
            reservedIdentifiers[id] = request.name
        }
        defer { reservedIdentifiers[id] = nil }
        if survey.system == .windows {
            try await refuseIdentityInUse(id)
        }
        try await reserve(names)
        defer { releaseNames(names) }
        try await checkImportRoom(survey, otherDisks: request.importOtherDisks != false, volume: request.volume)
        let creation = MachineCreation(
            id: id, request: request, phase: .copy,
            installationFile: InstallationFileRecord(name: source.name, size: survey.disk.estimate),
            importSurvey: survey)
        try await storing {
            try await stagingBundle { outOfBackups in
                try await store.beginCreation(creation, outOfBackups: outOfBackups)
            }
        }
        do {
            try? secrets.removeSecret(for: id.description)
            if let password = request.password, !password.isEmpty {
                try secrets.store(password, for: id.description)
            }
        } catch {
            await store.discardStaged(id)
            throw ServiceError.storageFailed(String(describing: error))
        }
        return creation
    }

    private static func clamp<Value: Comparable>(_ value: Value, to range: ClosedRange<Value>) -> Value {
        min(max(value, range.lowerBound), range.upperBound)
    }

    // An ASIF disk's size is known once it is converted (ADR-0147 point 1).
    private static func diskSize(of survey: ImportSurvey) -> UInt64 {
        max(survey.disk.virtualSize ?? 0, MachineConfiguration.minimumDiskSize)
    }

    private static func importedIdentifier(_ identity: ImportIdentity, survey: ImportSurvey) throws
        -> VirtualMachineID
    {
        guard survey.system == .windows else {
            if case .systemUUID = identity {
                throw ServiceError.machineRequestRefused(MachineRequestProblem(.identity, .identityNotForSystem))
            }
            return VirtualMachineID()
        }
        switch identity {
        case .keep:
            guard let found = survey.systemUUID else { throw ServiceError.importRefused(.systemUUIDUnknown) }
            return VirtualMachineID(found)
        case .systemUUID(let pasted):
            guard pasted.isUsableSystemUUID else {
                throw ServiceError.machineRequestRefused(MachineRequestProblem(.identity, .systemUUIDNotUsable))
            }
            return VirtualMachineID(pasted)
        case .new:
            return VirtualMachineID()
        }
    }

    // One PC per library: a UUID a machine, a staging bundle or a creation has is refused.
    private func refuseIdentityInUse(_ id: VirtualMachineID) async throws {
        if let machine = try await machines().first(where: { $0.id == id }) {
            throw ServiceError.importRefused(.identityInUse(machine: machine.name))
        }
        if let creation = try await creations().first(where: { $0.id == id }) {
            throw ServiceError.importRefused(.identityInUse(machine: creation.name))
        }
    }

    // Sources of sparse extents take what their grains and clusters hold, and an ASIF disk its file twice, which is
    // refused up front when it does not fit; one with flat, plain or RAW data skips its zeros and the copy's own bound
    // decides (ADR-0104, ADR-0147 point 7).
    func checkImportRoom(_ survey: ImportSurvey, otherDisks: Bool, volume target: String?) async throws {
        let disks = otherDisks ? survey.disks : [survey.disk]
        let needed = disks.filter(\.sparseOnly).map(\.room).saturatingSum
        guard needed > 0 else { return }
        var volume = try await libraryVolume(on: target)
        if needed > volume.available, await store.settleDeletes(within: Self.deleteWait) {
            volume = try await libraryVolume(on: target)
        }
        guard needed <= volume.available else {
            throw ServiceError.insufficientSpace(
                needed: needed, available: volume.available, volume: volume.name, purpose: .creation)
        }
    }

    // The machine in its staging bundle: for Windows the firmware, its variables naming Windows Boot Manager, a new TPM
    // and the Mac's local time; for Windows and Linux the OSMATES disc. Then its disks' current state from the handed
    // files, and a macOS machine's platform files; it joins the library once the files read the same at the end, with
    // what the conversion found of an ASIF disk (ADR-0117, ADR-0147).
    public func finishImport(
        _ creation: MachineCreation, source: HandedSource?, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let template = try template(named: creation.request.image)
        guard let recorded = creation.importSurvey, recorded.system == template.system else {
            throw ServiceError.invalidSpecification("\(creation.name) has no import recorded.")
        }
        guard let source else {
            throw ServiceError.installationFileNeeded(
                file: creation.installationFile?.name ?? creation.name, creation: creation.name, kind: .machine)
        }
        try refuseLibrarySource(source)
        var windows: WindowsImportFirmware?
        if case .windows(let boot)? = recorded.boot {
            let firmware = try await fetching { try await images.firmware(.edk2SecureBoot) }
            let zone = TimeZone(identifier: await hostLocale.current().timeZone) ?? .current
            let clock =
                RealTimeClockOffset(zoneOffset: zone.secondsFromGMT(for: .now)) ?? RealTimeClockOffset(seconds: 0)
            windows = WindowsImportFirmware(firmware: firmware, boot: boot, clock: clock)
        }
        let network = try await importedNetwork(for: creation.request, survey: recorded)
        var machine = try newImport(for: creation, template: template, survey: recorded, network: network)
        if let windows {
            machine.firmware = try await firmwareRecord(of: windows.firmware)
        }
        try await gate.allowLaunch()
        let bundle = try await storing { try await store.stageImport(machine, windows: windows) }
        let volume = try await libraryVolume(on: creation.request.volume)
        let limit = volume.available - min(volume.available, roomToRun())
        let otherDisks = creation.request.importOtherDisks != false
        let options = ImportConversion(
            otherDisks: otherDisks, macIdentifier: creation.request.importIdentity != .new)
        // The child surveys the files again before it writes the disk's first bytes.
        progress(.readingMachine)
        let total = (otherDisks ? recorded.disks : [recorded.disk]).map(\.estimate).saturatingSum
        let converted = try await resumable(creation, file: .machine) {
            try await importing(onto: creation.request.volume) {
                try await importer.convert(source, into: bundle.url, limit: limit, options: options) { written in
                    if written > 0 {
                        progress(.convertingDisk(written: min(written, total), total: total))
                    }
                }
            }
        }
        guard converted.disk.file == recorded.disk.file else {
            throw ServiceError.importRefused(.changedWhileRead(file: recorded.disk.file))
        }
        guard Self.isSameMachine(converted, as: recorded, otherDisks: otherDisks) else {
            throw ServiceError.importRefused(.otherMachine)
        }
        // An ASIF disk's size, and the other disks' sizes, are the conversion's.
        let joined = try newImport(for: creation, template: template, survey: converted, network: network)
        if joined != machine {
            try await storing { try await store.updateStaged(joined) }
        }
        progress(.finishing)
        try await storing { try await store.commitStaged(joined.id) }
        await joinedLibrary(joined)
        return joined
    }

    // A resume takes whatever files are handed, so they must read as the machine surveyed when the import began: its
    // system, its disks, its boot partition, and, when its settings gave them, its system UUID and its Mac platform
    // files. A renamed folder still is. An ASIF disk recorded before its conversion is compared by its file's size,
    // which the conversion lowered to the disk's when the file was larger.
    private static func isSameMachine(_ converted: ImportSurvey, as recorded: ImportSurvey, otherDisks: Bool) -> Bool {
        func same(_ one: ImportedDisk, _ other: ImportedDisk) -> Bool {
            guard one.format == other.format else { return false }
            guard let recordedSize = other.virtualSize else {
                return one.estimate == min(other.estimate, one.virtualSize ?? .max)
            }
            return one.virtualSize == recordedSize
        }
        guard converted.system == recorded.system, same(converted.disk, recorded.disk),
            !otherDisks
                || converted.otherDisks.count == recorded.otherDisks.count
                    && zip(converted.otherDisks, recorded.otherDisks).allSatisfy({ same($0, $1) }),
            recorded.systemUUID == nil || converted.systemUUID == recorded.systemUUID,
            converted.platformDigest == recorded.platformDigest
        else { return false }
        switch (converted.boot, recorded.boot) {
        case (.windows(let now)?, .windows(let then)?):
            return now.partition == then.partition && now.firstLBA == then.firstLBA && now.sectors == then.sectors
                && now.partitionGUID == then.partitionGUID
        case (let now?, let then?):
            return now == then
        case (_?, nil):
            return true
        case (nil, _):
            return false
        }
    }

    // Linux keeps its settings' MAC address unless a library machine has it or the person asked for a new identity
    // (ADR-0147 point 2); others get a new one, as ADR-0117 point 10 says.
    private func importedNetwork(for request: MachineRequest, survey: ImportSurvey) async throws -> NetworkAttachment {
        guard survey.system == .linux, request.importIdentity != .new, let found = survey.macAddress else {
            return .nat(macAddress: MACAddress.randomLocallyAdministered())
        }
        let inUse = try await machines().contains { $0.network?.macAddress == found }
        return .nat(macAddress: inUse ? MACAddress.randomLocallyAdministered() : found)
    }

    // A Windows machine's account comes from the agent's first signed-in user; a Linux or macOS machine's from the
    // request, else the same way. What the guest sees beside its identity is OSMates'.
    private func newImport(
        for creation: MachineCreation, template: MachineTemplate, survey: ImportSurvey, network: NetworkAttachment
    ) throws -> MachineConfiguration {
        let request = creation.request
        let system = template.system
        let identity: ImportRecord.Identity =
            switch system {
            case .linux, .freeBSD: network.macAddress == survey.macAddress ? .kept : .new
            case .windows, .macOS: request.importIdentity == .new ? .new : .kept
            }
        let otherDisks = request.importOtherDisks != false ? survey.otherDisks : []
        var leftBehind = survey.leftBehind
        if !survey.otherDisks.isEmpty, otherDisks.isEmpty {
            let names = survey.otherDisks.map(\.file)
            if let index = leftBehind.firstIndex(where: { if case .otherDisks = $0 { true } else { false } }),
                case .otherDisks(let unread) = leftBehind[index]
            {
                leftBehind[index] = .otherDisks(names + unread)
            } else {
                leftBehind.append(.otherDisks(names))
            }
        }
        var record = ImportRecord(survey, identity: identity)
        record.leftBehind = leftBehind
        if survey.raisesCPUCount, request.cpuCount == ImportSurvey.leastMacOSCPUCount {
            record.cpuCountInApp = survey.cpuCount
        }
        // An ASIF disk's size comes with its conversion, and the list with it: staged before, the machine lists none.
        let dataDisks =
            otherDisks.allSatisfy({ $0.virtualSize != nil })
            ? otherDisks.enumerated().compactMap { index, disk in
                disk.virtualSize.map {
                    DataDisk(file: MachineBundle.dataDiskName(index + 2), size: $0, from: disk.file)
                }
            } : []
        var machine = MachineConfiguration(
            id: creation.id, name: request.name, operatingSystem: system, cpuCount: request.cpuCount,
            memorySize: request.memorySize, diskSize: Self.diskSize(of: survey), network: network,
            display: request.display ?? template.display,
            account: GuestAccount(user: system == .windows ? "" : request.user ?? ""),
            clipboard: request.clipboard ?? .standard(for: system), creator: request.creator, lastBuild: appBuild,
            imported: record, dataDisks: dataDisks.isEmpty ? nil : dataDisks,
            diskBus: system == .linux ? survey.disk.controller?.bus : nil,
            egress: request.egress.flatMap { $0 == .open ? nil : $0 })
        if machine.takesSound {
            machine.sound = Self.newSound(muted: request.creator != nil)
        }
        do {
            try machine.validate()
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return machine
    }

    private func importing<Result: Sendable>(
        onto volume: String? = nil, _ operation: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await operation()
        } catch let problem as ImportProblem {
            throw ServiceError.importRefused(problem)
        } catch let exceeded as ImportRoomExceeded {
            let volume = try await libraryVolume(on: volume)
            throw ServiceError.insufficientSpace(
                needed: exceeded.needed, available: exceeded.available, volume: volume.name, purpose: .creation)
        } catch {
            return try await examining { throw error }
        }
    }
}

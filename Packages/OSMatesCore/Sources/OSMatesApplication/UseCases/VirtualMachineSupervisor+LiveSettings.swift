import Foundation
import OSMatesDomain

// Settings that change while a machine runs (ADR-0045).
extension VirtualMachineSupervisor {
    // The worker applies the change first, so a change it refuses is not recorded either. A machine's changes go one
    // at a time, each checked against what the one before left.
    public func change(_ change: MachineSettingChange, of name: String) async throws -> MachineInfo {
        try await self.change(change, of: name, narrowingOnly: false)
    }

    public func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        try await restart(named: name)
    }

    // A machine's policy now: the running machine's, else its configuration's.
    public func egressPolicy(of name: String) async throws -> EgressPolicy {
        let (configuration, record) = try await lookUp(name)
        if let record, !record.status.state.isFinal { return record.spec.egressPolicy }
        guard let configuration else { throw ServiceError.noSuchMachine(name) }
        return configuration.egressPolicy
    }

    // A policy that changed while machines run reaches them at once, in each machine's turn for settings: its worker
    // takes the clipboard off, the shares away and the network access narrowed. Configurations keep the person's
    // settings (ADR-0195). What a worker did not take, for osmatesd's log; its next start takes it.
    @discardableResult
    public func followManagedPolicy(_ managed: ManagedPolicy) async -> [String] {
        var failures: [String] = []
        for id in records.keys {
            let turn = Turn(machine: id, kind: .settings)
            await waitForTurn(turn)
            failures += await applyManagedPolicy(managed, to: id)
            endTurn(turn)
        }
        return failures
    }

    private func applyManagedPolicy(_ managed: ManagedPolicy, to id: VirtualMachineID) async -> [String] {
        guard let record = records[id], record.status.state == .running || record.status.state == .paused,
            let control = record.control
        else { return [] }
        var narrowed = record.spec
        guard !managed.apply(to: &narrowed).isEmpty else { return [] }
        var failures: [String] = []
        let name = record.status.name
        var changes: [MachineSettingChange] = []
        if narrowed.clipboard != record.spec.clipboard {
            changes.append(.clipboard(.off))
        }
        if narrowed.shares == nil {
            changes += (record.spec.shares ?? []).map { .unshare(name: $0.name) }
        }
        for change in changes {
            do {
                try await answered(by: id, call: "the organization's policy", within: timing.quickAnswer) {
                    try await control.apply(change)
                }
                if var spec = records[id]?.spec {
                    change.apply(to: &spec)
                    records[id]?.spec = spec
                }
            } catch {
                failures.append("\(name) did not take \(change): \(error)")
            }
        }
        if narrowed.egressPolicy != record.spec.egressPolicy {
            failures += await applyManagedEgress(narrowed.egress, to: id, control: control, name: name)
        }
        append(.settingsChanged, for: id, name: name)
        return failures
    }

    // As the person's change reaches a running machine, unrecorded; one that waits on a lost answer takes it at its
    // next start.
    private func applyManagedEgress(
        _ egress: EgressPolicy?, to id: VirtualMachineID, control: any MachineControl, name: String
    ) async -> [String] {
        guard let revision = records[id]?.egressRevision else {
            return ["\(name)'s network access is changing, so it takes the organization's at its next start"]
        }
        let policy = egress ?? .open
        // Until its answer comes, the change may or may not have reached the worker.
        records[id]?.egressRevision = nil
        do {
            let applied = try await answered(by: id, call: "the organization's policy", within: timing.quickAnswer) {
                try await control.applyEgress(policy, over: revision)
            }
            records[id]?.egressRevision = revision + 1
            records[id]?.spec.egress = egress
            append(
                .egressChanged(EgressChange(mode: policy.mode, restartNeeded: applied.restartNeeded)), for: id,
                name: name)
            return []
        } catch {
            return ["\(name) did not take the organization's network access: \(error)"]
        }
    }

    // `narrowingOnly`: an agent's edit, which may not let out anything the policy now does not. Grants come only
    // through the credential requests, whose placeholders osmatesd makes (ADR-0160).
    public func change(_ change: MachineSettingChange, of name: String, narrowingOnly: Bool) async throws
        -> MachineInfo
    {
        guard change.credential == nil else {
            throw ServiceError.invalidInput("A credential is granted, revoked and ended by its own requests.")
        }
        return try await changeInTurn(change, of: name, narrowingOnly: narrowingOnly)
    }

    // Turning on what the edition leaves out is refused; turning it off never is (ADR-0164 point 9).
    func changeInTurn(_ change: MachineSettingChange, of name: String, narrowingOnly: Bool = false) async throws
        -> MachineInfo
    {
        let (configuration, record) = try await lookUp(name)
        guard let id = configuration?.id ?? record?.status.id else {
            if let creation = try await library.creation(named: name) {
                throw ServiceError.creationExists(creation.name, interrupted: !isWorkedOn(creation.id))
            }
            throw ServiceError.noSuchMachine(name)
        }
        if let (feature, use) = change.editionUse {
            try await editions.require(feature, use)
        }
        // An install worker's machine joins the library from its staged configuration, which a change would miss.
        guard !isWorkedOn(id) else {
            throw ServiceError.creationExists(record?.status.name ?? name, interrupted: false)
        }
        if let configuration, !isActive(id) {
            try await refuseHeldElsewhere(configuration)
        }
        let turn = Turn(machine: id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        // An agent's edit narrows the policy the worker applies, not one a lost answer left behind.
        if case .egress = change {
            try await settleUnknownEgress(of: id)
        }
        if narrowingOnly, case .egress(let edit) = change, !edit.narrows(try await egressPolicy(of: name)) {
            throw ServiceError.notPermitted(
                PermissionDenial(operation: "Widening a machine's network access", reason: .personOnly))
        }
        let applied = try await apply(change, of: name)
        if case .appLaunchers(false) = change {
            await launchers?.launchersTurnedOff(id, name: configuration?.name ?? record?.status.name ?? name)
        }
        // A share the guest can write now is read for a repository before the answer says so (ADR-0168).
        if let shareWatch, let added = try? await writableShare(after: change, of: name) {
            _ = await shareWatch.repositoryShares(among: [added], waiting: Self.repositoryRead, fresh: true)
        }
        // By its identifier: a rename made the caller's name stale (ADR-0235).
        var info = try await info(of: id.description)
        if let applied {
            info.egress?.applied = applied
        }
        return info
    }

    static let repositoryRead = Duration.seconds(2)

    // A Release build has no such switch (ADR-0193 point 11).
    private func developerSwitch(_ change: MachineSettingChange, of configuration: MachineConfiguration?) -> Bool {
        #if DEBUG
            configuration.map { DeveloperSecureBoot.isSwitch(change, for: $0) } ?? false
        #else
            false
        #endif
    }

    private func writableShare(after change: MachineSettingChange, of name: String) async throws -> SharedFolder? {
        switch change {
        case .share(let share) where !share.readOnly:
            return share
        case .shareReadOnly(let shareName, false):
            let (configuration, record) = try await lookUp(name)
            return (configuration?.shares ?? record?.spec.shares)?.first {
                $0.name.lowercased() == shareName.lowercased()
            }
        default:
            return nil
        }
    }

    struct Turn: Hashable {
        enum Kind { case settings, manifests, networkRecords }

        var machine: VirtualMachineID?
        var kind: Kind

        // One for the library: a network change writes the record and then the configuration, and a start reads both
        // (ADR-0148 point 8, amended).
        static let networkRecords = Turn(machine: nil, kind: .networkRecords)
    }

    func waitForTurn(_ turn: Turn) async {
        await turns.take(turn)
    }

    func endTurn(_ turn: Turn) {
        turns.pass(turn)
    }

    // How an egress change reached the machine; nil for every other change.
    @discardableResult
    func apply(_ change: MachineSettingChange, of name: String) async throws -> EgressApplied? {
        let (configuration, record) = try await lookUp(name)
        guard configuration != nil || record?.status.state.isFinal == false else {
            throw ServiceError.noSuchMachine(name)
        }
        guard let current = configuration.map(library.spec(for:)) ?? record?.spec else {
            throw ServiceError.noSuchMachine(name)
        }
        // A growth writes the configuration too (ADR-0088).
        if let configuration, let job = growing[configuration.id] {
            throw ServiceError.diskBeingGrown(configuration.name, job: job)
        }
        // A template, a temporary machine and an agent's sandbox take a new name too (ADR-0235).
        if case .rename(let newName, let hostName) = change {
            try await rename(configuration, name: newName, hostName: hostName)
            return nil
        }
        if let configuration {
            try Self.refuseTemplate(configuration)
        }
        if let refused = configuration?.preset?.refusal(of: change, policy: current.egressPolicy) {
            throw ServiceError.agentSandbox(machine: current.name, refused: refused)
        }
        let managed = try await policy.managedPolicy()
        if let key = managed.refusal(of: change, current: current.egressPolicy) {
            throw ServiceError.managed(key, managed)
        }
        let isDeveloperSwitch = developerSwitch(change, of: configuration)
        let limits = configuration.map(library.resourceLimits(of:))
        do {
            if !isDeveloperSwitch {
                try change.validate(for: current, limits: limits)
            }
        } catch let error as ClipboardError {
            throw ServiceError.clipboardNotOnThisGuest(error.description)
        } catch let error as DragAndDropError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as AppLaunchersError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as EgressRequestError {
            throw ServiceError.invalidInput(error.description)
        } catch let error as SharedFolderError {
            throw ServiceError.invalidShare(error.description)
        } catch let error as ShortcutProfileError {
            throw ServiceError.shortcutsNotOnThisGuest(error.description)
        } catch let error as SoundError {
            throw ServiceError.soundNotOnThisMachine(error.description)
        } catch let error as CameraError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as RosettaError {
            throw ServiceError.rosettaNotOnThisMachine(error.description)
        } catch let error as AcceleratedGraphicsError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as DisplayError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as SecureBootError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as SecurityKeyError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as NestedVirtualizationError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as ResourceLimitsError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as ProcessorModelError {
            throw ServiceError.settingOutOfRange(error.description)
        } catch let error as PortForwardError {
            throw ServiceError.invalidForward(error.description)
        } catch let error as EgressRuleError {
            throw ServiceError.invalidEgressRule(rule: change.description, reason: error.description)
        } catch let error as CredentialError {
            throw ServiceError.invalidCredential(error.description)
        } catch let refusal as FixedAddressRefusal {
            throw ServiceError.fixedAddressRefused(refusal)
        } catch let refusal as NetworkInterfaceRefusal {
            throw ServiceError.settingOutOfRange(refusal.description)
        } catch DiscDriveError.noSuchDrive(let drive) {
            throw ServiceError.noDiscDrive(machine: current.name, drive: drive, required: false)
        } catch DiscDriveError.required(let drive) {
            throw ServiceError.noDiscDrive(machine: current.name, drive: drive, required: true)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        // A spec file's machine on Virtualization.framework has no config.json for its next start (ADR-0144 point 4).
        if configuration == nil, current.boot.engine == .virtualization {
            switch change {
            case .mute, .microphone: throw ServiceError.soundNotOnThisMachine(SoundError.takenFromSpecFile.description)
            default: break
            }
        }
        // Only a library machine holds grants, and a grant only a filtered run's policy allows (ADR-0160).
        if change.credential != nil {
            guard let configuration else {
                throw ServiceError.invalidInput(
                    "\(current.name) runs from a spec file; only machines in the library hold credentials.")
            }
            if case .grantCredential(let grant) = change {
                try await checkGrant(grant, on: configuration)
            }
            try await applyCredential(change, to: configuration, control: liveControl(of: configuration.id))
        }
        if case .egress(let edit) = change {
            return try await applyEgress(edit, current: current, configuration: configuration, record: record)
        }
        if case .disc(let disc) = change {
            try await applyDisc(disc, current: current, configuration: configuration, record: record)
            return nil
        }
        if case .share(let share) = change {
            try library.checkShares([share])
        }
        // A Mac port serves one machine at a time (ADR-0084).
        if case .forward(let forward) = change, let other = runningForwarder(of: forward.key, besides: current.id) {
            throw ServiceError.invalidForward(
                PortForwardError.forwardedByAnother(forward.key, machine: other).description)
        }
        // Hardware and the network only while the machine is stopped, so that memory snapshots stay consistent with
        // the hardware they record; the policy is only recorded (ADR-0079).
        let changeTiming = change.timing(for: current, on: library.host.macOS)
        switch changeTiming {
        case .live: break
        case .whileStopped, .anyTime:
            guard let configuration else {
                throw ServiceError.invalidSpecification(
                    "A machine from a spec file changes only its clipboard, shares, shortcuts, forwards, its network "
                        + "access, its mute, microphone and camera on the OSMates engine, and whether it keeps the Mac "
                        + "awake.")
            }
            // A network change writes the network's record, then the configuration, in one turn, which other network
            // changes and the starts that read the record wait for (ADR-0148 point 8, amended).
            let changesNetwork = if case .network = change { true } else { false }
            if changesNetwork {
                await waitForTurn(.networkRecords)
            }
            defer {
                if changesNetwork { endTurn(.networkRecords) }
            }
            if changeTiming == .whileStopped {
                if isActive(configuration.id) {
                    throw ServiceError.settingNeedsStoppedMachine(configuration.name)
                }
                // Its saved memory holds the hardware it was saved with (ADR-0064).
                if let refusal = await suspendedRefusal(of: configuration) {
                    throw refusal
                }
                // A revert writes the hardware of a memory snapshot back.
                if reverting.contains(configuration.id) {
                    throw ServiceError.machineBeingReverted(configuration.name)
                }
            }
            // One name, one kind: the machine's next start would be refused by a network of that name with another
            // spec (ADR-0148). A fixed address is the network's record's, written before the configuration: a record
            // whose machine does not name its network keeps nothing.
            if case .network(let choice, let address, let interface) = change {
                let machines = try await library.machines()
                let running = await networks.networks()
                if let wanted = choice.network,
                    let taken = KnownNetwork.taking(
                        wanted, from: configuration.id, library: machines, running: running,
                        records: try loadNetworkRecords())
                {
                    throw ServiceError.networkNameTaken(taken.spec, machines: taken.machines)
                }
                // Checked first, so that a refused interface leaves the addresses as they were.
                if let interface, let target = choice.network {
                    try recordNetworkInterface(interface, of: target, running: running, saving: false)
                }
                try recordFixedAddress(
                    address, of: configuration, on: choice, library: machines, running: running)
                if let interface, let target = choice.network {
                    try recordNetworkInterface(interface, of: target, running: running)
                }
            }
            #if DEBUG
                if isDeveloperSwitch, case .secureBoot(let on) = change {
                    try await library.setDeveloperSecureBoot(on, of: configuration)
                }
            #endif
            let recorded: MachineConfiguration
            do {
                recorded = try await library.record(change, for: configuration)
            } catch {
                if change.credential != nil {
                    await restoreCredentials(of: configuration, control: liveControl(of: configuration.id))
                }
                throw error
            }
            append(.settingsChanged, for: configuration.id, name: configuration.name)
            if let event = await credentialEvent(of: change, before: configuration) {
                append(.credential(event), for: configuration.id, name: configuration.name)
            }
            switch change {
            case .snapshotPolicy:
                await prune(recorded, kinds: SnapshotOrigin.Kind.allCases)
            // The window's agent line says whether the session is recorded.
            case .recording:
                if leases.lease(of: configuration.id) != nil {
                    await showControl(on: configuration.id)
                }
            default:
                break
            }
            return nil
        }
        // A paused machine's worker takes the change at once, and its guest sees it once it runs (ADR-0046).
        if let record, !record.status.state.isFinal {
            guard record.status.state == .running || record.status.state == .paused, let control = record.control
            else { throw ServiceError.workerNotReady(record.status.name) }
            switch change {
            // A bind that meets a port in use probes it, with a 1 s limit for each address (ADR-0084).
            case .forward, .unforward:
                try await answered(by: record.status.id, call: "the forward change", within: Self.forwardChangeAnswer) {
                    try await control.apply(change)
                }
            default:
                try await control.apply(change)
            }
            if var spec = records[record.status.id]?.spec {
                change.apply(to: &spec)
                records[record.status.id]?.spec = spec
            }
        }
        if let configuration {
            try await library.record(change, for: configuration)
        }
        if let id = configuration?.id ?? record?.status.id {
            append(.settingsChanged, for: id, name: configuration?.name ?? record?.status.name ?? name)
        }
        return nil
    }

    // A name at any time; a host name while the machine is shut down, which ssh reaches at once and a Linux guest takes
    // at its next start. A running machine's record takes the new name, and its worker, once it checked in, retitles
    // its windows; one that checks in later reads it in its assignment (ADR-0235 points 8 and 9).
    private func rename(_ configuration: MachineConfiguration?, name: String?, hostName: String?) async throws {
        guard let configuration else {
            throw ServiceError.invalidSpecification("A machine from a spec file takes its name from the file.")
        }
        guard name != nil || hostName != nil else {
            throw ServiceError.invalidInput("Give a new name, a new host name, or both.")
        }
        let id = configuration.id
        if let hostName, hostName != configuration.hostName {
            if isActive(id) { throw ServiceError.settingNeedsStoppedMachine(configuration.name) }
            if let refusal = await suspendedRefusal(of: configuration) { throw refusal }
            if reverting.contains(id) { throw ServiceError.machineBeingReverted(configuration.name) }
        }
        let recorded = try await library.record(.rename(name: name, hostName: hostName), for: configuration)
        if recorded.name != configuration.name {
            records[id]?.spec.name = recorded.name
            records[id]?.status.name = recorded.name
            if let record = records[id], !record.status.state.isFinal, let control = record.control {
                // The name is recorded; a window that keeps the old title until its next start is all a lost answer
                // costs.
                _ = try? await answered(by: id, call: "the new name", within: timing.quickAnswer) {
                    try await control.apply(.rename(name: recorded.name, hostName: nil))
                }
            }
            append(.renamed(from: configuration.name, to: recorded.name), for: id, name: recorded.name)
            await launchers?.machineRenamed(id, from: configuration.name, to: recorded.name)
        }
        if recorded.hostName != configuration.hostName {
            records[id]?.status.hostName = recorded.hostName
            append(.hostNameChanged(from: configuration.hostName, to: recorded.hostName), for: id, name: recorded.name)
        }
        append(.settingsChanged, for: id, name: recorded.name)
    }

    // A running machine's worker changes the disc, waiting for its guest, then osmatesd records it; a shut-down library
    // machine's is recorded after the path is checked, and its next start opens it. A suspended machine keeps the drive
    // its memory holds (ADR-0152).
    private func applyDisc(
        _ change: DiscChange, current: VirtualMachineSpec, configuration: MachineConfiguration?, record: Record?
    ) async throws {
        let name = configuration?.name ?? current.name
        if let disc = change.disc {
            try library.checkDisc(disc)
        }
        if let record, !record.status.state.isFinal {
            let id = record.status.id
            switch record.status.state {
            case .running, .paused: break
            case .starting: throw ServiceError.discNotNow(machine: name, .starting)
            default: throw ServiceError.discNotNow(machine: name, .stopping)
            }
            if record.installation != nil { throw ServiceError.discNotNow(machine: name, .creating) }
            guard let control = record.control else { throw ServiceError.workerNotReady(name) }
            do {
                try await answered(by: id, call: "the disc change", within: Self.discChangeAnswer) {
                    try await control.apply(.disc(change))
                }
            } catch {
                // A change that failed part way can have taken the old disc out.
                Task { await settleDiscs(of: id) }
                throw error
            }
            if var spec = records[id]?.spec {
                MachineSettingChange.disc(change).apply(to: &spec)
                records[id]?.spec = spec
            }
            if let configuration {
                try await library.record(.disc(change), for: configuration)
                // The worker's disc event came before the record.
                append(.settingsChanged, for: id, name: name)
            }
            return
        }
        guard let configuration else { throw ServiceError.discNotNow(machine: name, .fromSpecFile) }
        if await suspendedRefusal(of: configuration) != nil {
            throw ServiceError.discNotNow(machine: name, .suspended)
        }
        if reverting.contains(configuration.id) {
            throw ServiceError.machineBeingReverted(configuration.name)
        }
        if let disc = change.disc {
            try await library.checkDiscVolume(disc, for: configuration)
        }
        let before = configuration.disc
        try await library.record(.disc(change), for: configuration)
        if let before, change.drive == 1 {
            append(
                .discEjected(drive: 1, name: DiscFile.name(of: before), by: .person), for: configuration.id, name: name)
        }
        if let disc = change.disc {
            append(.discInserted(drive: change.drive, name: DiscFile.name(of: disc)), for: configuration.id, name: name)
        }
    }

    // 15 seconds for the image to open and go in, 10 for the guest to eject the disc it holds, 5 to spare.
    static let discChangeAnswer = Duration.seconds(30)

    static let noDiscController = "it does not say whether its run had a USB controller for discs"

    // The worker applies the policy by its run's path, then osmatesd records it (ADR-0086 decision 13). A spec-file
    // machine on the direct path takes an allowlist only from its spec: it has no restart that would apply it.
    private func applyEgress(
        _ edit: EgressEdit, current: VirtualMachineSpec, configuration: MachineConfiguration?, record: Record?
    ) async throws -> EgressApplied {
        let before = configuration?.egressPolicy ?? current.egressPolicy
        let policy = edit.applied(to: before)
        // Its next start would be direct, and the services would get the placeholders (ADR-0160 point 4).
        if let configuration, !configuration.grants.isEmpty, before.filtersRuns(on: configuration.engine),
            !policy.filtersRuns(on: configuration.engine)
        {
            throw ServiceError.openAccessWithCredentials(
                machine: configuration.name, credentials: await grantedNames(of: configuration))
        }
        var applied = EgressApplied.atNextStart
        var path: EgressPath?
        if let record, !record.status.state.isFinal {
            let id = record.status.id
            guard record.status.state == .running || record.status.state == .paused, let control = record.control
            else { throw ServiceError.workerNotReady(record.status.name) }
            if configuration == nil, policy.mode == .allowlist {
                let status = try await answered(by: id, call: "the network access", within: timing.quickAnswer) {
                    try await control.egressStatus()
                }
                if status.run != .filtered {
                    throw ServiceError.egressAllowlistNeedsSpec(machine: record.status.name)
                }
            }
            guard let revision = records[id]?.egressRevision else { throw ServiceError.egressChangedMeanwhile }
            // Until its answer comes, the change may or may not have reached the worker.
            records[id]?.egressRevision = nil
            applied = try await answered(by: id, call: "the network access change", within: timing.quickAnswer) {
                try await control.applyEgress(policy, over: revision)
            }
            records[id]?.egressRevision = revision + 1
            records[id]?.spec.egress = policy == .open ? nil : policy
            path = try? await answered(by: id, call: "the network access", within: timing.quickAnswer) {
                try await control.egressStatus()
            }.path
        }
        if let configuration {
            let recorded = try await library.record(.egress(.replace(policy)), for: configuration)
            // A host the policy no longer allows loses its route at once (ADR-0160).
            if !recorded.grants.isEmpty {
                await replanCredentials(of: recorded)
            }
        }
        if let id = configuration?.id ?? record?.status.id {
            let name = configuration?.name ?? record?.status.name ?? current.name
            append(.settingsChanged, for: id, name: name)
            append(
                .egressChanged(EgressChange(mode: policy.mode, path: path, restartNeeded: applied.restartNeeded)),
                for: id, name: name)
        }
        return applied
    }

    // A running machine's from its worker; a stopped one's from its configuration.
    func egressStatus(of configuration: MachineConfiguration?, _ record: Record?) async -> EgressStatus? {
        if let record, record.status.state == .running || record.status.state == .paused, let control = record.control,
            let status = try? await answered(
                by: record.status.id, call: "the network access", within: timing.quickAnswer,
                {
                    try await control.egressStatus()
                })
        {
            return status
        }
        guard let policy = configuration?.egressPolicy ?? record.map({ $0.spec.egressPolicy }) else { return nil }
        let engine = configuration?.engine ?? record?.spec.boot.engine
        return EgressStatus(policy: policy, pathFollowsPolicy: engine == .virtualization)
    }

    public func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        let control = try await machineShowingItsScreen(id, display: display)
        return try await answered(by: id, call: "the screenshot", within: timing.screenshotAnswer) {
            try await control.screenshot(display: display, maxPixelSize: nil)
        }
    }

    public func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await displayState(of: id, with: machineShowingItsScreen(id, display: display), display: display)
    }

    func displayState(of id: VirtualMachineID, with control: any MachineControl, display: Int = 0)
        async throws -> DisplayState
    {
        try await answered(by: id, call: "the display's state", within: timing.quickAnswer) {
            try await control.displayState(display: display)
        }
    }

    // Displays count from 0; the running machine's spec says how many it has (ADR-0188).
    func checkDisplay(_ display: Int, of id: VirtualMachineID) throws {
        guard display != 0, let spec = records[id]?.spec else { return }
        do {
            try spec.checkDisplay(display)
        } catch {
            throw ServiceError.invalidInput(String(describing: error))
        }
    }
}

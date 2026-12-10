import Foundation
import OSMatesDomain

// Holds the session to its grants and lease whatever `osmates mcp` or `osmates agent` filters (ADR-0077). One serves
// each connection; what the session started is AgentAccess's, so every connection of it reaches it (ADR-0143).
public struct AgentGate: Sendable {
    public let session: AgentSession
    let supervisor: VirtualMachineSupervisor
    let queue: JobQueue
    let access: AgentAccess
    let files: any HostFileSystem
    // OSMates' own folders, which no path of an agent's reaches (ADR-0098 point 12).
    let protectedFolders: [URL]

    public init(
        session: AgentSession, supervisor: VirtualMachineSupervisor, queue: JobQueue, access: AgentAccess,
        files: any HostFileSystem, protectedFolders: [URL] = []
    ) {
        self.session = session
        self.supervisor = supervisor
        self.queue = queue
        self.access = access
        self.files = files
        self.protectedFolders = protectedFolders
    }

    private var holder: LeaseHolder { LeaseHolder(session) }

    // A request that names the machine by its identifier reads its configuration alone (ADR-0074 point 14).
    private func lookUp(_ id: VirtualMachineID) async throws -> MachineFacts {
        try await supervisor.facts(of: id)
    }

    private func lookUp(_ name: String, countingSnapshots: Bool = false) async throws -> MachineFacts {
        try await supervisor.facts(of: name, countingSnapshots: countingSnapshots)
    }

    // The holder's every call renews its lease; a change takes it when it is free. What reaches the guest of a
    // suspended machine says how it resumes, and takes no lease (ADR-0064).
    private func authorize(_ operation: AgentOperation, _ facts: MachineFacts?) async throws {
        try await access.authorize(operation, for: session, on: facts)
        guard let id = operation.machine else { return }
        if operation.reachesGuest {
            try await supervisor.refuseIfSuspended(id)
        }
        if operation.needsControl {
            _ = try await supervisor.takeControl(of: id, for: holder, takingSnapshot: operation.kind != .delete)
        } else {
            await supervisor.renewControl(of: id, by: session.id)
        }
    }

    private func authorize(_ operations: [AgentOperation], _ facts: [String: MachineFacts]) async throws {
        for operation in operations {
            let machine = operation.machine.flatMap { id in facts.values.first { $0.id == id } }
            try await authorize(operation, machine)
        }
    }

    // A run without the virtio GPU and a driver install are the person's, from the command line (ADR-0114).
    private static func refuseAgents(_ options: StartOptions) throws {
        if options.basicDisplay {
            throw personOnly("Starting a machine on its basic display")
        }
        if options.installsDrivers {
            throw personOnly("Installing the app's Windows drivers")
        }
    }

    private static func personOnly(_ what: String) -> ServiceError {
        .notPermitted(PermissionDenial(operation: what, reason: .personOnly))
    }
}

extension AgentGate: VirtualMachineService {
    public func status() async throws -> ServiceStatus {
        var status = try await supervisor.status()
        status.imageCache = nil
        return status
    }

    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        throw Self.personOnly("Starting a machine from a spec file")
    }

    // An ephemeral machine's workspace is taken at the stop, whatever an agent's session says (ADR-0082 point 11).
    public func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
        async throws -> String?
    {
        let facts = try await lookUp(id)
        try await authorize(.stop(facts), facts)
        return try await supervisor.stop(id, force: force, workspace: .take, discardingMemory: discardingMemory)
    }

    // A suspend is a stop that keeps the machine's memory (ADR-0064).
    public func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        let facts = try await lookUp(name)
        try await authorize(.stop(facts), facts)
        return try await supervisor.suspendMachine(named: name)
    }

    public func pause(_ id: VirtualMachineID) async throws {
        throw Self.personOnly("Pausing a machine")
    }

    public func resume(_ id: VirtualMachineID) async throws {
        throw Self.personOnly("Resuming a paused machine")
    }

    // Every machine, so that the person can name one and the agent ask for it (ADR-0077 point 1).
    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        try await supervisor.virtualMachines()
    }

    public func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await seen(try await supervisor.info(of: machine, includingSpace: includingSpace), facts)
    }

    // What an agent reads of a machine, in vm_info and in a change's answer.
    private func seen(_ info: MachineInfo, _ facts: MachineFacts) async throws -> MachineInfo {
        var info = info
        info.access = try await access.machineAccess(for: session, on: [facts]).first
        // An agent learns no name of the Mac's sound devices, through any tool or resource (ADR-0099 point 13).
        info.sound = info.sound?.withoutMacDevices
        // Nor the Mac's cameras, which the setting names too (ADR-0198).
        info.camera = info.camera?.withoutMacDevices
        info.configuration?.camera?.device = nil
        // Nor where a bundle is on the Mac: it works through OSMates, not the bundle's files (ADR-0159).
        info.bundle = nil
        // Nor other clients' grants, which only the person reads (ADR-0077 point 11, ADR-0243).
        info.reach?.agents = nil
        return info
    }

    // The settings an agent changes are the network access, only to narrow it, with scope network and the lease
    // (ADR-0086 decision 13), and a machine's name with scope lifecycle; its host name is the person's (ADR-0235).
    // A rule it asks for is the person's to add, through a question each time (ADR-0242).
    public func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo {
        switch change {
        case .egress(.request(let request)):
            return try await requestEgress(request, of: machine)
        case .egress:
            let facts = try await lookUp(machine)
            try await authorize(.egress(facts), facts)
            return try await seen(try await supervisor.change(change, of: machine, narrowingOnly: true), facts)
        case .rename(_, _?):
            throw Self.personOnly("Changing a machine's host name")
        case .rename(_?, nil):
            let facts = try await lookUp(machine)
            try await authorize(.rename(facts), facts)
            return try await seen(try await supervisor.change(change, of: machine), facts)
        default:
            throw Self.personOnly("Changing a machine's settings or shares")
        }
    }

    public func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        throw Self.personOnly("Restarting a machine; an agent stops it, then starts it")
    }

    // The person's Allow lets this one call through, which adds the rule as their change (ADR-0242).
    private func requestEgress(_ request: EgressRequest, of machine: String) async throws -> MachineInfo {
        let facts = try await lookUp(machine)
        do {
            try request.validate()
        } catch {
            throw ServiceError.invalidInput(error.description)
        }
        let policy = try await supervisor.egressPolicy(of: facts.id.description)
        switch policy.mode {
        case .open,
            .allowlist where policy.rules.contains(request.rule):
            try await authorize(.egress(facts), facts)
            return try await seen(try await supervisor.info(of: facts.id.description, includingSpace: false), facts)
        case .blocked:
            throw Self.personOnly("Opening a blocked machine's network")
        case .allowlist:
            try await authorize(.egress(facts, requesting: request), facts)
            return try await seen(
                try await supervisor.change(.egress(.allow([request.rule])), of: facts.id.description), facts)
        }
    }

    public func usbDevices(of machine: String) async throws -> USBDeviceListing {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await supervisor.usbDevices(of: machine)
    }

    // The full profile's, with scope usb and the lease (ADR-0191).
    public func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange {
        let facts = try await lookUp(machine)
        try await authorize(.usb(facts), facts)
        return try await supervisor.attachUSB(device, to: machine)
    }

    public func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange {
        let facts = try await lookUp(machine)
        try await authorize(.usb(facts), facts)
        return try await supervisor.detachUSB(device, from: machine)
    }

    public func remountShares(of machine: String) async throws -> ShareMount {
        throw Self.personOnly("Mounting a machine's shares again")
    }

    public func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport {
        throw Self.personOnly("Isolating a machine")
    }

    public func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        try await observe(id)
        return try await supervisor.screenshot(of: id, display: display)
    }

    public func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await observe(id)
        return try await supervisor.displayState(of: id, display: display)
    }

    public func waitForDisplay(
        of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration
    ) async throws -> DisplayWait {
        try await observe(id)
        return try await supervisor.waitForDisplay(of: id, display: display, until: condition, timeout: timeout)
    }

    private func observe(_ id: VirtualMachineID) async throws {
        let facts = try await lookUp(id)
        try await authorize(.observe(facts), facts)
    }

    public func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
        try await perform(actions, on: id, by: .osmatesd, frame: frame)
    }

    // A window shown for the person takes their keys (ADR-0074 point 8).
    public func showWindow(of id: VirtualMachineID) async throws {
        throw Self.personOnly("Showing a machine's window")
    }

    public func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        let facts = try await lookUp(machine)
        try await authorize(.input(facts), facts)
        return try await supervisor.resizeDisplay(
            of: machine, display: display, width: width, height: height, scale: scale)
    }

    public func setSeamless(machine: String, on: Bool) async throws -> SeamlessState {
        let facts = try await lookUp(machine)
        try await authorize(.input(facts), facts)
        return try await supervisor.setSeamless(machine: machine, on: on)
    }

    public func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        let facts = try await lookUp(id)
        switch request {
        case .startProcess(_, let process, true), .writeInput(let process, _, _, _, _),
            .readOutput(let process, _, _, _, _), .waitForProcess(let process, _), .signalProcess(let process, _),
            .releaseProcess(let process):
            guard await access.owns(process, on: id, by: session) else {
                throw ServiceError.notThisSessionsProcess(process)
            }
        // An earlier read holds the screen as it was, which another session may not have been allowed to see
        // (ADR-0142).
        case .accessibilityTree(.changes(let since, _)):
            guard await access.got(read: since, on: id, by: session) else {
                throw ServiceError.noSuchElementRead(since)
            }
        default:
            break
        }
        try await authorize(AgentOperation.classify(request, on: facts), facts)
        // The session picks the id, and may send the start again before any answer came (ADR-0071).
        if case .startProcess(_, let process, false) = request {
            await access.started(process, on: id, by: session)
        }
        let reply = try await supervisor.guest(request, in: id)
        if case .accessibilityTree(let read) = reply {
            await access.received(read: read.id, on: id, by: session)
        }
        return reply
    }

    public func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
        try await observe(id)
        return try await supervisor.waitForGuestAgent(of: id, upTo: wait)
    }

    public func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification {
        let facts = try await lookUp(machine)
        try await authorize(.input(facts), facts)
        return try await supervisor.signIn(machine, assumingLocked: assumingLocked, origin: .agent)
    }

    public func setPassword(_ password: String, of machine: String) async throws {
        throw Self.personOnly("Setting a machine's password")
    }

    public func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        throw Self.personOnly("Reaching a machine with ssh")
    }

    public func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle {
        throw Self.personOnly("Opening a stream to a guest's port")
    }

    // A listing observes; a change needs scope network and the lease, and the person answers each request that adds
    // (ADR-0084).
    public func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]
    {
        let facts = try await lookUp(machine)
        if adding.isEmpty && removing.isEmpty {
            try await authorize(.observe(facts), facts)
        } else {
            try await authorize(.forward(facts, adding: adding), facts)
        }
        return try await supervisor.changeForwards(of: machine, adding: adding, removing: removing)
    }

    public func templates() async throws -> [MachineTemplate] {
        try await supervisor.templates()
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        try await supervisor.latestRestoreImage()
    }

    public func library(includingSpace: Bool) async throws -> LibraryListing {
        var listing = try await supervisor.library(includingSpace: includingSpace)
        for index in listing.machines.indices {
            listing.machines[index].bundle = nil
            listing.machines[index].configuration?.camera?.device = nil
        }
        return listing
    }

    // Settings stay the person's (ADR-0124 point 7).
    public func setMachineBackups(included: Bool) async throws {
        throw Self.personOnly("Changing backups")
    }

    public func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail? {
        try await observe(machine)
        return try await supervisor.thumbnail(of: machine)
    }

    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws
        -> InstallationFileInfo
    {
        try await authorize(.makeMachine(.create), nil)
        return try await supervisor.inspectInstallationFile(file, for: template)
    }

    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await authorize(.makeMachine(.create), nil)
        return try await supervisor.inspectDiskImage(file)
    }

    // Another app's machine is read from a host path the person approves each time (ADR-0117).
    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try await authorize(.makeMachine(.create), nil)
        if let path = try approvedPath(of: source) {
            try await authorize(.hostFile(path, for: "is read to import a machine"), nil)
        }
        return try await supervisor.surveyImport(source)
    }

    // A file the client opened for writing, which only the person's own app and command line hand.
    public func writePreparationDisc(into file: FileHandle) async throws {
        try? file.close()
        throw Self.personOnly("Saving the preparation disc")
    }

    // What the person approves, by the path a descriptor has: an ISO's or a disk image's file, which a link may have
    // named, or for another app's machine its one file or the folder all its files lie in, as their entries say. The
    // client's own folder is never taken (ADR-0117).
    private func approvedPath(of source: HandedSource?) throws -> String? {
        guard let source, !source.files.isEmpty else { return nil }
        if source.folder == nil, let file = source.file {
            return files.path(of: file)
        }
        var folders: Set<String> = []
        var paths: [String] = []
        for file in source.files {
            guard let path = files.path(of: file), path.hasSuffix("/" + file.name) else {
                throw ServiceError.invalidInput("A handed file is not where its folder's entries say.")
            }
            paths.append(path)
            folders.insert(String(path.dropLast(file.name.count + 1)))
        }
        guard folders.count == 1, let folder = folders.first else {
            throw ServiceError.invalidInput("The handed files do not lie in one folder.")
        }
        return source.files.count == 1 ? paths[0] : folder
    }

    // The Mac fetches what an agent names, outside any guest's network rule; only a disk image matching its checksum
    // reaches a machine (ADR-0090).
    public func offeredChecksum(for url: URL) async throws -> URL? {
        try await authorize(.makeMachine(.create), nil)
        return try await supervisor.offeredChecksum(for: url)
    }

    // An image's URL has the Mac ask its server for the size.
    public func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        if imageURL != nil {
            try await authorize(.makeMachine(.create), nil)
        }
        return try await supervisor.storageEstimate(
            template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
    }

    // An agent's clone is its own, with no shares, the clipboard off (ADR-0077 point 4) and its source's recording
    // unless a preset sets it (ADR-0101 point 2).
    public func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        var request = try agents(request)
        let name: String
        if let named = request.source {
            name = named
        } else {
            name = try await supervisor.agentTemplate().name
        }
        request.source = name
        let source = try await lookUp(name)
        try await refuseWiderEgress(request)
        try await authorize([.cloneSource(source), .makeMachine(.clone)], [name: source])
        return try await supervisor.cloneMachine(request)
    }

    // Making a template takes a machine from the person who started it (ADR-0161).
    public func makeTemplate(of machine: String) async throws -> MachineDetails {
        throw Self.personOnly("Making a template")
    }

    public func removeTemplate(of machine: String) async throws -> MachineDetails {
        throw Self.personOnly("Turning a template back into a machine")
    }

    // An agent's clone is never wider than its source (ADR-0086 decision 13), as a job or at once, and an agent
    // sandbox never wider than the network the preset gives it (ADR-0082 point 12).
    private func refuseWiderEgress(_ clone: CloneRequest) async throws {
        guard let egress = clone.egress, let name = clone.source else { return }
        let source = try await supervisor.egressPolicy(of: name)
        let widest = clone.preset.map { $0.egress(from: source).policy } ?? source
        guard !EgressEdit.replace(egress).narrows(widest) else { return }
        throw Self.personOnly("Cloning a machine with wider network access than its source's")
    }

    // A clone bound to the session is owned by the session's process, which osmatesd knows; an agent names no process
    // (ADR-0143).
    private func agents(_ request: CloneRequest) throws -> CloneRequest {
        guard request.ownerProcess == nil else {
            throw ServiceError.invalidInput(
                "An agent's clone names no owner process; bind it to the session to stop it when the session ends.")
        }
        var request = request
        if request.boundToSession {
            // A remote session has no process for the clone to end with.
            guard let process = session.id.process else {
                throw ServiceError.invalidInput(
                    "A clone can't be bound to a session over HTTP yet; delete it when you're done with it.")
            }
            request.ownerProcess = process.processIdentifier
            request.boundToSession = false
        }
        request.creator = session.client.key
        request.shares = []
        request.clipboard = .off
        request.recording = nil
        request.sharesSourceAccess = false
        request.muted = true
        return request
    }

    public func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try Self.refuseAgents(options)
        let facts = try await lookUp(name)
        try await authorize(.start(facts), facts)
        return try await supervisor.startMachine(named: name, options: options)
    }

    public func deleteMachine(named name: String) async throws {
        let facts = try await lookUp(name, countingSnapshots: true)
        try await authorize(.delete(facts, by: session.client.key), facts)
        try await supervisor.deleteMachine(named: name)
    }

    public func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool)
        async throws -> SnapshotRecord
    {
        let facts = try await lookUp(machine)
        try await authorize(.snapshot(facts), facts)
        return try await supervisor.createSnapshot(
            of: machine, named: name, includingMemory: includingMemory, force: force, by: session.client.name)
    }

    // An agent's snapshots are its own kind; a coding session's is the person's command's (ADR-0163).
    public func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord {
        throw Self.personOnly("Taking the snapshot of a coding session")
    }

    public func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await supervisor.snapshots(of: machine, includingReclaimableBytes: includingReclaimableBytes)
    }

    public func revert(_ machine: String, to snapshot: String) async throws -> RevertResult {
        let facts = try await lookUp(machine)
        try await authorize(.revert(facts), facts)
        // The guest hears an agent reverted it (ADR-0131).
        return try await RevertContext.$by.withValue(.agent) {
            try await supervisor.revert(machine, to: snapshot)
        }
    }

    // A session's snapshot is the person's way back (ADR-0077 point 11). A name several snapshots share finds none here
    // and is refused by the supervisor.
    public func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws {
        let facts = try await lookUp(machine)
        let found = try? await supervisor.snapshotRecords(of: machine).find(snapshot)
        if found?.session != nil {
            throw Self.personOnly("Deleting the snapshot an agent's session began with")
        }
        try await authorize(.snapshot(facts), facts)
        try await supervisor.deleteSnapshot(found?.id.uuidString ?? snapshot, of: machine, force: force)
    }

    public func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws
        -> SnapshotRecord
    {
        throw Self.personOnly("Renaming or keeping a snapshot")
    }

    public func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data? {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await supervisor.snapshotScreen(snapshot, of: machine)
    }

    public func resourceLimits(of machine: String) async throws -> ResourceLimits {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await supervisor.resourceLimits(of: machine)
    }

    public func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String {
        let facts = try await lookUp(machine)
        try await authorize(.observe(facts), facts)
        return try await supervisor.log(source, of: machine, limit: limit)
    }

    // Of all machines: only those the client observes, waiting as long for one of theirs.
    public func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        if let machine {
            let facts = try await lookUp(machine)
            try await authorize(.observe(facts), facts)
            return try await supervisor.events(after: sequence, of: machine, waiting: wait)
        }
        let deadline = ContinuousClock.now + wait
        var after = sequence
        var observed: [VirtualMachineID: Bool] = [:]
        while true {
            let left = max(.zero, deadline - ContinuousClock.now)
            let events = try await supervisor.events(after: after, of: nil, waiting: left)
            var shown: [VirtualMachineEvent] = []
            for event in events {
                if observed[event.machine] == nil {
                    observed[event.machine] = await access.holds(.observe, on: .machine(event.machine), for: session)
                }
                if observed[event.machine] == true {
                    shown.append(event)
                }
            }
            after = events.last?.sequence ?? after
            if !shown.isEmpty || ContinuousClock.now >= deadline || events.isEmpty {
                return shown
            }
        }
    }

    public func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        let facts = try await lookUp(machine)
        try await access.authorize(.control(facts), for: session, on: facts)
        return try await supervisor.takeControl(
            of: facts.id, for: holder, minutes: minutes, waiting: min(wait, .seconds(30)))
    }

    public func releaseControl(of machine: String) async throws {
        try await supervisor.releaseControl(of: try await lookUp(machine).id, by: session.id)
    }

    public func control(_ change: PersonControl, of machine: String) async throws -> MachineLease? {
        throw Self.personOnly("Pausing, resuming or ending an agent's session")
    }

    public func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws
        -> RevertResult
    {
        throw Self.personOnly("Undo Agent Session")
    }
}

extension AgentGate: JobService {
    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        let request = try await namingAgentTemplate(try agents(request))
        // Only what can delete a machine asks about its snapshots.
        let deletes =
            switch request {
            case .deleteMachine, .workspaceDiff: true
            default: false
            }
        var facts: [String: MachineFacts] = [:]
        for name in Self.machines(of: request) {
            facts[name] = try await self.lookUp(name, countingSnapshots: deletes)
        }
        if case .startMachine(_, _, let options) = request {
            try Self.refuseAgents(options)
        }
        var operations: [AgentOperation]
        do {
            operations = try AgentOperation.classify(
                request, by: session.client.key, media: try approvedPath(of: media),
                diffs: supervisor.workspaces()?.diffs.path(percentEncoded: false) ?? ""
            ) { name in
                guard let found = facts[name] else { throw ServiceError.noSuchMachine(name) }
                return found
            }
        } catch AgentOperationError.personOnly(let what) {
            throw Self.personOnly(what)
        }
        if case .cloneMachine(let clone) = request {
            try await refuseWiderEgress(clone)
        }
        // A diff of a stopped machine starts and stops it, and deletes a throwaway clone then (ADR-0082 point 13).
        if case .workspaceDiff(let name, _) = request, let machine = facts[name] {
            let diff = try await supervisor.workspaceDiffStarts(name)
            if diff.starts {
                operations += [.start(machine), .stop(machine)]
            }
            if diff.deletes {
                operations.append(.delete(machine, by: session.client.key))
            }
        }
        try await authorize(operations, facts)
        let status = try await queue.startJob(request, media: media)
        await access.started(status.id, by: session)
        return status
    }

    // A run or a clone that names no machine takes the template for agents, which only the person makes (ADR-0162).
    private func namingAgentTemplate(_ request: JobRequest) async throws -> JobRequest {
        switch request {
        case .cloneMachine(var clone) where clone.source == nil:
            clone.source = try await supervisor.agentTemplate().name
            return .cloneMachine(clone)
        case .run(var run) where run.source == nil:
            run.source = try await supervisor.agentTemplate().name
            return .run(run)
        default:
            return request
        }
    }

    // The machines a job names, which the rules look at.
    private static func machines(of request: JobRequest) -> [String] {
        switch request {
        case .createMachine, .resumeCreation, .compactDisk: []
        case .cloneMachine(let clone): clone.source.map { [$0] } ?? []
        case .run(let run): run.source.map { [$0] } ?? []
        default: [request.machine]
        }
    }

    // osmatesd fills in who made a machine, and copies name the Mac's paths as the person is shown them.
    private func agents(_ request: JobRequest) throws -> JobRequest {
        switch request {
        case .createMachine(var machine):
            // A share is the person's to give, at creation as later (ADR-0201).
            if machine.shares?.isEmpty == false {
                throw Self.personOnly("Sharing a folder of this Mac with a new machine")
            }
            machine.creator = session.client.key
            return .createMachine(machine)
        case .cloneMachine(let clone):
            return .cloneMachine(try agents(clone))
        case .transfer(var transfer):
            if transfer.direction == .pull {
                try Self.refuseOptionName(of: transfer.paths.guest)
            }
            transfer.paths.host = try resolved(transfer.paths.host)
            return .transfer(transfer)
        case .run(var run):
            run.copiesIn = try run.copiesIn.map { FileCopy(host: try resolved($0.host), guest: $0.guest) }
            run.copiesOut = try run.copiesOut.map { copy in
                try Self.refuseOptionName(of: copy.guest)
                return FileCopy(host: try resolved(copy.host), guest: copy.guest)
            }
            if var workspace = run.workspace {
                workspace.folder = try resolved(workspace.folder)
                run.workspace = workspace
            }
            run.diffOutput = try run.diffOutput.map(resolved)
            return .run(run)
        case .workspacePush(let machine, var workspace, let replace):
            workspace.folder = try resolved(workspace.folder)
            return .workspacePush(machine: machine, request: workspace, replace: replace)
        case .workspaceDiff(let machine, let output):
            return .workspaceDiff(machine: machine, output: try output.map(resolved))
        case .clipboard(var transfer):
            transfer.paths = try transfer.paths.map(resolved)
            return .clipboard(transfer)
        default:
            return request
        }
    }

    // Before any question: what the person would be asked about is never an agent's.
    private func resolved(_ path: String) throws -> String {
        let resolved: String
        do {
            resolved = try files.resolve(path).path
        } catch {
            throw ServiceError.invalidInput("\(path) on this Mac cannot be used: \(error)")
        }
        guard !URL(filePath: resolved).lastPathComponent.hasPrefix("-") else {
            throw ServiceError.invalidInput(
                "\(path) has a name that starts with -, which an agent cannot use on this Mac; rename it first.")
        }
        let onVolume = URL(filePath: files.volumePath(resolved))
        for folder in protectedFolders {
            let protected = URL(filePath: files.volumePath(folder.path(percentEncoded: false)))
            guard !SharedFolder.overlap(onVolume, protected) else {
                throw ServiceError.invalidInput(
                    "\(path) is in or holds OSMates' own folders; an agent cannot copy to or from there.")
            }
        }
        return resolved
    }

    // What a pull brings takes the guest's name when the Mac's path is a folder.
    private static func refuseOptionName(of guestPath: String) throws {
        guard !GuestFile.lastComponent(of: guestPath).hasPrefix("-") else {
            throw ServiceError.invalidInput(
                "\(guestPath) has a name that starts with -, which an agent cannot copy to this Mac; rename it in the "
                    + "guest first.")
        }
    }

    // The session's own jobs, and those of machines its client observes.
    private func mayRead(_ status: JobStatus) async -> Bool {
        if await access.owns(status.id, by: session) { return true }
        guard let machine = try? await lookUp(status.machine) else { return false }
        return await access.holds(.observe, on: .machine(machine.id), for: session)
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        guard await mayRead(try await queue.job(id, waiting: .zero)) else {
            throw ServiceError.noSuchJob(id.description)
        }
        return try await queue.job(id, waiting: wait)
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        guard await mayRead(try await queue.job(id, waiting: .zero)) else {
            throw ServiceError.noSuchJob(id.description)
        }
        return try await queue.jobOutput(id, stream: stream, at: offset, length: length, waiting: wait)
    }

    public func cancelJob(_ id: JobID) async throws {
        guard await access.owns(id, by: session) else { throw ServiceError.notThisSessionsJob(id.description) }
        try await queue.cancelJob(id)
    }

    public func jobs() async throws -> [JobStatus] {
        var shown: [JobStatus] = []
        for status in try await queue.jobs() where await mayRead(status) {
            shown.append(status)
        }
        return shown
    }
}

extension AgentGate: AgentAccessService {
    public func permissions() async throws -> AgentPermissions {
        throw Self.personOnly("Reading the person's grants")
    }

    public func grant(_ request: GrantRequest) async throws -> PermissionGrant {
        throw Self.personOnly("Granting permissions")
    }

    public func revoke(_ request: RevokeRequest) async throws -> Int {
        throw Self.personOnly("Revoking permissions")
    }

    public func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions {
        throw Self.personOnly("Setting an agent's profile")
    }

    public func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        throw Self.personOnly("Reading the questions for the person")
    }

    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
        throw Self.personOnly("Answering a question for the person")
    }

    public func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome {
        try await access.waitForApproval(id, for: session, waiting: wait)
    }

    public func machineAccess() async throws -> [MachineAccess] {
        var machines: [MachineFacts] = []
        for status in try await supervisor.virtualMachines() {
            if let machine = try? await lookUp(status.id) {
                machines.append(machine)
            }
        }
        return try await access.machineAccess(for: session, on: machines)
    }
}

// The agent's input passes its grants and lease before it reaches the machine as its session's (ADR-0074, ADR-0077).
extension AgentGate: ClientSessions {
    public func perform(
        _ actions: [InputAction], on id: VirtualMachineID, by caller: InputCaller, frame: FrameID?
    ) async throws {
        let facts = try await lookUp(id)
        try await authorize(.input(facts), facts)
        try await supervisor.perform(actions, on: id, by: caller, origin: .agent, frame: frame)
    }

    public func sessionEnded(_ caller: InputCaller) async {
        await supervisor.sessionEnded(caller)
    }
}

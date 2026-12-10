import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd as a client reaches it, each call recorded by name; `status` can be made to fail or never answer, and any
// call to answer late.
public final class TracedService: VirtualMachineService {
    public enum StatusScript: Sendable {
        case answers
        case fails(ServiceError)
        case hangs
    }

    private let service: any VirtualMachineService
    private let state = Mutex<
        (calls: [String], status: StatusScript, delays: [String: Duration], frames: [FrameID?])
    >(([], .answers, [:], []))

    public init(_ service: any VirtualMachineService) {
        self.service = service
    }

    public var calls: [String] {
        state.withLock { $0.calls }
    }

    public var performedFrames: [FrameID?] {
        state.withLock { $0.frames }
    }

    public var statusScript: StatusScript {
        get { state.withLock { $0.status } }
        set { state.withLock { $0.status = newValue } }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    public func delay(_ call: String, by duration: Duration) {
        state.withLock { $0.delays[call] = duration }
    }

    private let changeAnswers = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    private let settingChanges = Mutex<(changes: [MachineSettingChange], refusal: ServiceError?)>(([], nil))

    // The settings changes asked for, in order, refused or not.
    public var changes: [MachineSettingChange] {
        settingChanges.withLock { $0.changes }
    }

    // What every settings change answers with, until nil, instead of reaching osmatesd.
    public var changeRefusal: ServiceError? {
        get { settingChanges.withLock { $0.refusal } }
        set { settingChanges.withLock { $0.refusal = newValue } }
    }

    // From now, osmatesd takes each `change` and its answer waits, as one that comes back after a later request.
    public func holdChangeAnswers() {
        changeAnswers.withLock { $0.holds = true }
    }

    public var heldChangeAnswers: Int {
        changeAnswers.withLock { $0.waiting.count }
    }

    // The oldest waiting answer.
    public func releaseChangeAnswer() {
        changeAnswers.withLock { $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }?.resume()
    }

    public func stopHoldingChangeAnswers() {
        let waiting = changeAnswers.withLock { state in
            state.holds = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private func current(_ name: String) async throws -> any VirtualMachineService {
        let delay = state.withLock { state in
            state.calls.append(name)
            return state.delays[name]
        }
        if let delay {
            try await clock.sleep(for: delay)
        }
        return service
    }

    public func status() async throws -> ServiceStatus {
        let service = try await current("status")
        switch statusScript {
        case .answers: return try await service.status()
        case .fails(let error): throw error
        case .hangs:
            try await Task.sleep(for: .seconds(3600))
            throw CancellationError()
        }
    }
    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        try await current("start").start(spec)
    }
    public func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
        async throws
        -> String?
    {
        try await current(force ? "forceStop" : "stop").stop(
            id, force: force, workspace: workspace, discardingMemory: discardingMemory)
    }
    public func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        try await current("suspendMachine").suspendMachine(named: name)
    }
    public func pause(_ id: VirtualMachineID) async throws { try await current("pause").pause(id) }
    public func resume(_ id: VirtualMachineID) async throws { try await current("resume").resume(id) }
    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        try await current("virtualMachines").virtualMachines()
    }
    public func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo {
        try await current("info").info(of: machine, includingSpace: includingSpace)
    }
    public func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo {
        let answer: Result<MachineInfo, any Error>
        let refusal = settingChanges.withLock { state in
            state.changes.append(change)
            return state.refusal
        }
        do {
            let service = try await current("change")
            if let refusal { throw refusal }
            answer = .success(try await service.change(change, of: machine))
        } catch {
            answer = .failure(error)
        }
        await withCheckedContinuation { continuation in
            let held = changeAnswers.withLock { state in
                if state.holds { state.waiting.append(continuation) }
                return state.holds
            }
            if !held { continuation.resume() }
        }
        return try answer.get()
    }
    public func remountShares(of machine: String) async throws -> ShareMount {
        try await current("remountShares").remountShares(of: machine)
    }
    public func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport {
        try await current("isolate").isolate(machine, network: network)
    }
    public func usbDevices(of machine: String) async throws -> USBDeviceListing {
        try await current("usbDevices").usbDevices(of: machine)
    }
    public func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange {
        try await current("attachUSB").attachUSB(device, to: machine)
    }
    public func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange {
        try await current("detachUSB").detachUSB(device, from: machine)
    }
    public func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        try await current("screenshot").screenshot(of: id, display: display)
    }
    public func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await current("displayState").displayState(of: id, display: display)
    }
    public func waitForDisplay(
        of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration
    ) async throws -> DisplayWait {
        try await current("waitForDisplay").waitForDisplay(
            of: id, display: display, until: condition, timeout: timeout)
    }
    public func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
        state.withLock { $0.frames.append(frame) }
        try await current("perform").perform(actions, on: id, frame: frame)
    }
    public func showWindow(of id: VirtualMachineID) async throws { try await current("showWindow").showWindow(of: id) }
    public func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        try await current("resizeDisplay").resizeDisplay(
            of: machine, display: display, width: width, height: height, scale: scale)
    }
    public func setSeamless(machine: String, on: Bool) async throws -> SeamlessState {
        try await current("setSeamless").setSeamless(machine: machine, on: on)
    }
    public func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        try await current("guest").guest(request, in: id)
    }
    public func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
        try await current("waitForGuestAgent").waitForGuestAgent(of: id, upTo: wait)
    }
    public func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification {
        try await current("signIn").signIn(machine, assumingLocked: assumingLocked)
    }
    public func setPassword(_ password: String, of machine: String) async throws {
        try await current("setPassword").setPassword(password, of: machine)
    }
    public func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        try await current("sshEndpoint").sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
    }
    public func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle {
        try await current("openGuestStream").openGuestStream(of: machine, port: port)
    }
    public func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]
    {
        try await current("changeForwards").changeForwards(of: machine, adding: adding, removing: removing)
    }
    public func templates() async throws -> [MachineTemplate] { try await current("templates").templates() }
    public func latestRestoreImage() async throws -> RestoreImage {
        try await current("latestRestoreImage").latestRestoreImage()
    }
    public func library(includingSpace: Bool) async throws -> LibraryListing {
        try await current("library").library(includingSpace: includingSpace)
    }
    public func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail? {
        try await current("thumbnail").thumbnail(of: machine)
    }
    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws -> InstallationFileInfo {
        try await current("inspectInstallationFile").inspectInstallationFile(file, for: template)
    }
    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await current("inspectDiskImage").inspectDiskImage(file)
    }
    public func offeredChecksum(for url: URL) async throws -> URL? {
        try await current("offeredChecksum").offeredChecksum(for: url)
    }
    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try await current("surveyImport").surveyImport(source)
    }
    public func writePreparationDisc(into file: FileHandle) async throws {
        try await current("writePreparationDisc").writePreparationDisc(into: file)
    }
    public func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        try await current("storageEstimate").storageEstimate(
            template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
    }
    public func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        try await current("cloneMachine").cloneMachine(request)
    }
    public func makeTemplate(of machine: String) async throws -> MachineDetails {
        try await current("makeTemplate").makeTemplate(of: machine)
    }
    public func removeTemplate(of machine: String) async throws -> MachineDetails {
        try await current("removeTemplate").removeTemplate(of: machine)
    }
    public func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try await current("startMachine").startMachine(named: name, options: options)
    }
    public func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        try await current("restartMachine").restartMachine(named: name)
    }
    public func deleteMachine(named name: String) async throws {
        try await current("deleteMachine").deleteMachine(named: name)
    }

    public func setMachineBackups(included: Bool) async throws {
        try await current("setMachineBackups").setMachineBackups(included: included)
    }
    public func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool)
        async throws -> SnapshotRecord
    {
        try await current("createSnapshot").createSnapshot(
            of: machine, named: name, includingMemory: includingMemory, force: force)
    }
    public func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord {
        try await current("snapshotCodeSession").snapshotCodeSession(of: machine, agent: agent)
    }
    public func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        try await current("snapshots").snapshots(of: machine, includingReclaimableBytes: includingReclaimableBytes)
    }
    public func revert(_ machine: String, to snapshot: String) async throws -> RevertResult {
        try await current("revert").revert(machine, to: snapshot)
    }
    public func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws {
        try await current("deleteSnapshot").deleteSnapshot(snapshot, of: machine, force: force)
    }
    public func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws
        -> SnapshotRecord
    {
        try await current("editSnapshot").editSnapshot(snapshot, of: machine, edit)
    }
    public func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data? {
        try await current("snapshotScreen").snapshotScreen(snapshot, of: machine)
    }
    public func resourceLimits(of machine: String) async throws -> ResourceLimits {
        try await current("resourceLimits").resourceLimits(of: machine)
    }
    public func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String {
        try await current("log").log(source, of: machine, limit: limit)
    }
    public func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        try await current("events").events(after: sequence, of: machine, waiting: wait)
    }
    public func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        try await current("acquireControl").acquireControl(of: machine, minutes: minutes, waiting: wait)
    }
    public func releaseControl(of machine: String) async throws {
        try await current("releaseControl").releaseControl(of: machine)
    }
    public func control(_ change: PersonControl, of machine: String) async throws -> MachineLease? {
        try await current("control").control(change, of: machine)
    }
    public func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws
        -> RevertResult
    {
        try await current("undoAgentSession").undoAgentSession(of: machine, expecting: snapshot)
    }
}

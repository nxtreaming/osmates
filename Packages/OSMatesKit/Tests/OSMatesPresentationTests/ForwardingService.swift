import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization

// osmatesd as a client sees it across a restart: the supervisor it reaches changes, requests fail while it is gone,
// and it counts its requests.
final class ForwardingService: VirtualMachineService {
    private let state: Mutex<(service: any VirtualMachineService, calls: [String: Int], outage: (any Error)?)>

    init(_ service: any VirtualMachineService) {
        state = Mutex((service, [:], nil))
    }

    func restart(as service: any VirtualMachineService) {
        state.withLock {
            $0.service = service
            $0.outage = nil
        }
    }

    // Until `restart(as:)`.
    func interrupt(with error: any Error) {
        state.withLock { $0.outage = error }
    }

    func calls(_ name: String) -> Int {
        state.withLock { $0.calls[name] ?? 0 }
    }

    private let callCounts = Mutex<[String: CountWatch]>([:])

    private func callCount(_ name: String) -> CountWatch {
        callCounts.withLock { counts in
            if let count = counts[name] { return count }
            let count = CountWatch()
            counts[name] = count
            return count
        }
    }

    // Under the state's lock, so that the counts' waits see them in order.
    private func called(_ name: String, in calls: inout [String: Int]) {
        calls[name, default: 0] += 1
        callCount(name).set(calls[name] ?? 0)
    }

    // Returns once the request was asked `count` times in all, as they come: false only when the test's time limit or
    // its cancel ended the wait.
    func untilCalls(_ name: String, atLeast count: Int) async -> Bool {
        await callCount(name).until { $0 >= count }
    }

    var callCount: Int {
        state.withLock { $0.calls.values.reduce(0, +) }
    }

    private let origins = Mutex<Set<AuditOrigin?>>([])

    // The origins the requests carried, which the XPC client sends (ADR-0180).
    var requestOrigins: Set<AuditOrigin?> {
        origins.withLock { $0 }
    }

    private let inspections = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    private let injected = Mutex<[VirtualMachineEvent]>([])

    // Events the next request for events gives after osmatesd's own.
    func inject(_ events: [VirtualMachineEvent]) {
        injected.withLock { $0 += events }
    }

    // Inspections of a chosen file wait until they are released, the newest first.
    func holdInspections() {
        inspections.withLock { $0.holds = true }
    }

    var heldInspections: Int {
        inspections.withLock { $0.waiting.count }
    }

    func releaseNewestInspection() {
        inspections.withLock { $0.waiting.popLast() }?.resume()
    }

    private let spaceRequests = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    // Requests that count a machine's space wait until they are released, as a bundle with many files keeps them.
    func holdSpaceRequests() {
        spaceRequests.withLock { $0.holds = true }
    }

    var heldSpaceRequests: Int {
        spaceRequests.withLock { $0.waiting.count }
    }

    func releaseSpaceRequests() {
        let waiting = spaceRequests.withLock { state in
            state.holds = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private let listings = Mutex<(holds: Int, waiting: [CheckedContinuation<Void, Never>])>((0, []))

    // The next `count` listings are read now and answered only when released, after a later change.
    func holdListings(_ count: Int) {
        listings.withLock { $0.holds = count }
    }

    var heldListings: Int {
        listings.withLock { $0.waiting.count }
    }

    private let heldListingCount = CountWatch()

    // Returns once `count` listings wait for `releaseListings()`, as they come: false only when the test's time limit
    // or its cancel ended the wait.
    func untilHeldListings(_ count: Int) async -> Bool {
        await heldListingCount.until { $0 == count }
    }

    func releaseListings() {
        let waiting = listings.withLock { state in
            defer {
                state.waiting = []
                heldListingCount.set(0)
            }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private let reads = Mutex<(holds: Int, waiting: [CheckedContinuation<Void, Never>])>((0, []))

    // The next `count` reads of a machine are read now and answered only when released, after a later change.
    func holdReads(_ count: Int) {
        reads.withLock { $0.holds = count }
    }

    var heldReads: Int {
        reads.withLock { $0.waiting.count }
    }

    func releaseReads() {
        let waiting = reads.withLock { state in
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private let changes = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    // Changes wait until they are released before they reach osmatesd.
    func holdChanges() {
        changes.withLock { $0.holds = true }
    }

    var heldChanges: Int {
        changes.withLock { $0.waiting.count }
    }

    func releaseChanges() {
        let waiting = changes.withLock { state in
            state.holds = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private let windowShows = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    private let refusesShows = Mutex(false)

    // Requests to show a window fail, as for a worker that is not ready.
    var refusesWindowShows: Bool {
        get { refusesShows.withLock { $0 } }
        set { refusesShows.withLock { $0 = newValue } }
    }

    // Requests to show a window wait until they are released, as a worker that has yet to answer leaves them.
    func holdWindowShows() {
        windowShows.withLock { $0.holds = true }
    }

    var heldWindowShows: Int {
        windowShows.withLock { $0.waiting.count }
    }

    func releaseWindowShows() {
        let waiting = windowShows.withLock { state in
            state.holds = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private func current(_ name: String) throws -> any VirtualMachineService {
        origins.withLock { _ = $0.insert(AuditContext.origin) }
        return try state.withLock { state in
            called(name, in: &state.calls)
            if let outage = state.outage { throw outage }
            return state.service
        }
    }

    func status() async throws -> ServiceStatus { try await current("status").status() }
    func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        try await current("start").start(spec)
    }
    func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool) async throws
        -> String?
    {
        try await current(force ? "forceStop" : "stop").stop(
            id, force: force, workspace: workspace, discardingMemory: discardingMemory)
    }
    func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        try await current("suspendMachine").suspendMachine(named: name)
    }
    func pause(_ id: VirtualMachineID) async throws { try await current("pause").pause(id) }
    func resume(_ id: VirtualMachineID) async throws { try await current("resume").resume(id) }
    func virtualMachines() async throws -> [VirtualMachineStatus] {
        try await current("virtualMachines").virtualMachines()
    }
    // Each counts as `info`, and one that asks for the space as `infoWithSpace` too (ADR-0124).
    func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo {
        if includingSpace {
            state.withLock { called("infoWithSpace", in: &$0.calls) }
            if spaceRequests.withLock({ $0.holds }) {
                await withCheckedContinuation { continuation in
                    spaceRequests.withLock { $0.waiting.append(continuation) }
                }
            }
        }
        let info = try await current("info").info(of: machine, includingSpace: includingSpace)
        let holds = reads.withLock { state in
            defer { state.holds = max(state.holds - 1, 0) }
            return state.holds > 0
        }
        if holds {
            await withCheckedContinuation { continuation in
                reads.withLock { $0.waiting.append(continuation) }
            }
        }
        return info
    }
    func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo {
        await withCheckedContinuation { continuation in
            let held = changes.withLock { state in
                if state.holds { state.waiting.append(continuation) }
                return state.holds
            }
            if !held { continuation.resume() }
        }
        return try await current("change").change(change, of: machine)
    }
    func remountShares(of machine: String) async throws -> ShareMount {
        try await current("remountShares").remountShares(of: machine)
    }
    func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport {
        try await current("isolate").isolate(machine, network: network)
    }
    func usbDevices(of machine: String) async throws -> USBDeviceListing {
        try await current("usbDevices").usbDevices(of: machine)
    }
    func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange {
        try await current("attachUSB").attachUSB(device, to: machine)
    }
    func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange {
        try await current("detachUSB").detachUSB(device, from: machine)
    }
    func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        try await current("screenshot").screenshot(of: id, display: display)
    }
    func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await current("displayState").displayState(of: id, display: display)
    }
    func waitForDisplay(of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration)
        async throws -> DisplayWait
    {
        try await current("waitForDisplay").waitForDisplay(of: id, display: display, until: condition, timeout: timeout)
    }
    func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
        try await current("perform").perform(actions, on: id, frame: frame)
    }
    func showWindow(of id: VirtualMachineID) async throws {
        let service = try current("showWindow")
        await withCheckedContinuation { continuation in
            let held = windowShows.withLock { state in
                if state.holds { state.waiting.append(continuation) }
                return state.holds
            }
            if !held { continuation.resume() }
        }
        if refusesWindowShows {
            throw ServiceError.workerNotReady(id.description)
        }
        try await service.showWindow(of: id)
    }
    func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        try await current("resizeDisplay").resizeDisplay(
            of: machine, display: display, width: width, height: height, scale: scale)
    }
    func setSeamless(machine: String, on: Bool) async throws -> SeamlessState {
        try await current("setSeamless").setSeamless(machine: machine, on: on)
    }
    func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        try await current("guest").guest(request, in: id)
    }
    func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
        try await current("waitForGuestAgent").waitForGuestAgent(of: id, upTo: wait)
    }
    func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification {
        try await current("signIn").signIn(machine, assumingLocked: assumingLocked)
    }
    func setPassword(_ password: String, of machine: String) async throws {
        try await current("setPassword").setPassword(password, of: machine)
    }
    func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        try await current("sshEndpoint").sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
    }
    func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle {
        try await current("openGuestStream").openGuestStream(of: machine, port: port)
    }
    func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]
    {
        try await current("changeForwards").changeForwards(of: machine, adding: adding, removing: removing)
    }
    func templates() async throws -> [MachineTemplate] { try await current("templates").templates() }
    func latestRestoreImage() async throws -> RestoreImage {
        try await current("latestRestoreImage").latestRestoreImage()
    }
    func library(includingSpace: Bool) async throws -> LibraryListing {
        if includingSpace {
            state.withLock { called("libraryWithSpace", in: &$0.calls) }
        }
        let listing = try await current("library").library(includingSpace: includingSpace)
        let holds = listings.withLock { state in
            defer { state.holds = max(state.holds - 1, 0) }
            return state.holds > 0
        }
        if holds {
            await withCheckedContinuation { continuation in
                listings.withLock { state in
                    state.waiting.append(continuation)
                    heldListingCount.set(state.waiting.count)
                }
            }
        }
        return listing
    }
    func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail? {
        try await current("thumbnail").thumbnail(of: machine)
    }
    func inspectInstallationFile(_ file: HandedFile, for template: String) async throws -> InstallationFileInfo {
        await withCheckedContinuation { continuation in
            let waits = inspections.withLock { inspections in
                if inspections.holds { inspections.waiting.append(continuation) }
                return inspections.holds
            }
            if !waits { continuation.resume() }
        }
        return try await current("inspectInstallationFile").inspectInstallationFile(file, for: template)
    }
    func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        await withCheckedContinuation { continuation in
            let waits = inspections.withLock { inspections in
                if inspections.holds { inspections.waiting.append(continuation) }
                return inspections.holds
            }
            if !waits { continuation.resume() }
        }
        return try await current("inspectDiskImage").inspectDiskImage(file)
    }
    func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try await current("surveyImport").surveyImport(source)
    }

    func writePreparationDisc(into file: FileHandle) async throws {
        try await current("writePreparationDisc").writePreparationDisc(into: file)
    }

    func offeredChecksum(for url: URL) async throws -> URL? {
        try await current("offeredChecksum").offeredChecksum(for: url)
    }
    func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        try await current("storageEstimate").storageEstimate(
            template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume)
    }
    func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        try await current("cloneMachine").cloneMachine(request)
    }
    func makeTemplate(of machine: String) async throws -> MachineDetails {
        try await current("makeTemplate").makeTemplate(of: machine)
    }
    func removeTemplate(of machine: String) async throws -> MachineDetails {
        try await current("removeTemplate").removeTemplate(of: machine)
    }
    func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try await current("startMachine").startMachine(named: name, options: options)
    }
    func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        try await current("restartMachine").restartMachine(named: name)
    }
    func deleteMachine(named name: String) async throws {
        try await current("deleteMachine").deleteMachine(named: name)
    }

    func setMachineBackups(included: Bool) async throws {
        try await current("setMachineBackups").setMachineBackups(included: included)
    }
    func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool) async throws
        -> SnapshotRecord
    {
        try await current("createSnapshot").createSnapshot(
            of: machine, named: name, includingMemory: includingMemory, force: force)
    }
    func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord {
        try await current("snapshotCodeSession").snapshotCodeSession(of: machine, agent: agent)
    }
    func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        try await current("snapshots").snapshots(of: machine, includingReclaimableBytes: includingReclaimableBytes)
    }
    func revert(_ machine: String, to snapshot: String) async throws -> RevertResult {
        try await current("revert").revert(machine, to: snapshot)
    }
    func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws {
        try await current("deleteSnapshot").deleteSnapshot(snapshot, of: machine, force: force)
    }
    func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws -> SnapshotRecord {
        try await current("editSnapshot").editSnapshot(snapshot, of: machine, edit)
    }
    func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data? {
        try await current("snapshotScreen").snapshotScreen(snapshot, of: machine)
    }
    func resourceLimits(of machine: String) async throws -> ResourceLimits {
        try await current("resourceLimits").resourceLimits(of: machine)
    }
    func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String {
        try await current("log").log(source, of: machine, limit: limit)
    }
    func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        let events = try await current("events").events(after: sequence, of: machine, waiting: wait)
        return events
            + injected.withLock { injected in
                defer { injected = [] }
                return injected
            }
    }
    func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        try await current("acquireControl").acquireControl(of: machine, minutes: minutes, waiting: wait)
    }
    func releaseControl(of machine: String) async throws {
        try await current("releaseControl").releaseControl(of: machine)
    }
    func control(_ change: PersonControl, of machine: String) async throws -> MachineLease? {
        try await current("control").control(change, of: machine)
    }
    func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws -> RevertResult {
        try await current("undoAgentSession").undoAgentSession(of: machine, expecting: snapshot)
    }
}

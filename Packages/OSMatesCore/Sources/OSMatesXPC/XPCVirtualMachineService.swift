import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain

public struct XPCVirtualMachineService: VirtualMachineService, JobService, AgentAccessService {
    private let connection: DaemonConnection

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    private func send<Value>(
        _ request: DaemonRequest, _ operation: String, attaching file: HandedFile? = nil,
        handing source: HandedSource? = nil, _ extract: (DaemonReply) -> Value?
    ) async throws -> Value {
        let attachment =
            try source.map { XPCObject(try MessageEnvelope.attachment(for: $0)) }
            ?? file.map { XPCObject(try MessageEnvelope.attachment(for: $0)) }
        guard let value = extract(try await connection.send(request, attachment: attachment).reply) else {
            throw XPCTransportError.unexpectedReply(operation)
        }
        return value
    }

    private func perform(_ request: DaemonRequest, _ operation: String) async throws {
        try await send(request, operation) { if case .done = $0 { () } else { nil } }
    }

    public func status() async throws -> ServiceStatus {
        try await send(.status, "status") { if case .status(let status) = $0 { status } else { nil } }
    }

    public func start(_ spec: VirtualMachineSpec) async throws -> VirtualMachineStatus {
        try await send(.start(spec), "start") { if case .virtualMachine(let status) = $0 { status } else { nil } }
    }

    public func stop(_ id: VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
        async throws -> String?
    {
        try await send(
            .stop(id, force: force, workspace: workspace, discardingMemory: discardingMemory), "stop"
        ) {
            if case .stopped(let path) = $0 { .some(path) } else { nil }
        }
    }

    public func suspendMachine(named name: String) async throws -> VirtualMachineStatus {
        try await send(.suspendMachine(named: name), "suspendMachine") {
            if case .virtualMachine(let status) = $0 { status } else { nil }
        }
    }

    public func pause(_ id: VirtualMachineID) async throws {
        try await perform(.pause(id), "pause")
    }

    public func resume(_ id: VirtualMachineID) async throws {
        try await perform(.resume(id), "resume")
    }

    public func virtualMachines() async throws -> [VirtualMachineStatus] {
        try await send(.listVirtualMachines, "listVirtualMachines") {
            if case .virtualMachines(let statuses) = $0 { statuses } else { nil }
        }
    }

    public func info(of machine: String, includingSpace: Bool) async throws -> MachineInfo {
        try await send(.info(machine: machine, includingSpace: includingSpace), "info") {
            if case .info(let info) = $0 { info } else { nil }
        }
    }

    public func change(_ change: MachineSettingChange, of machine: String) async throws -> MachineInfo {
        try await send(.changeSetting(change, machine: machine), "changeSetting") {
            if case .info(let info) = $0 { info } else { nil }
        }
    }

    public func remountShares(of machine: String) async throws -> ShareMount {
        try await send(.remountShares(machine: machine), "remountShares") {
            if case .shareMount(let mount) = $0 { mount } else { nil }
        }
    }

    public func isolate(_ machine: String, network: IsolationNetwork) async throws -> IsolationReport {
        try await send(.isolate(machine: machine, network: network), "isolate") {
            if case .isolation(let report) = $0 { report } else { nil }
        }
    }

    public func usbDevices(of machine: String) async throws -> USBDeviceListing {
        try await send(.usbDevices(machine: machine), "usbDevices") {
            if case .usbDevices(let listing) = $0 { listing } else { nil }
        }
    }

    public func attachUSB(_ device: USBDeviceSelector, to machine: String) async throws -> USBDeviceChange {
        try await send(.attachUSB(device, machine: machine), "attachUSB") {
            if case .usbDeviceChange(let change) = $0 { change } else { nil }
        }
    }

    public func detachUSB(_ device: USBDeviceSelector, from machine: String) async throws -> USBDeviceChange {
        try await send(.detachUSB(device, machine: machine), "detachUSB") {
            if case .usbDeviceChange(let change) = $0 { change } else { nil }
        }
    }

    public func screenshot(of id: VirtualMachineID, display: Int) async throws -> Screenshot {
        try await send(.screenshot(id, display: display), "screenshot") {
            if case .screenshot(let image) = $0 { image } else { nil }
        }
    }

    public func displayState(of id: VirtualMachineID, display: Int) async throws -> DisplayState {
        try await send(.displayState(id, display: display), "displayState") {
            if case .displayState(let state) = $0 { state } else { nil }
        }
    }

    public func waitForDisplay(
        of id: VirtualMachineID, display: Int, until condition: DisplayCondition, timeout: Duration
    ) async throws -> DisplayWait {
        try await send(.waitForDisplay(id, display: display, until: condition, timeout: timeout), "waitForDisplay") {
            if case .displayWait(let wait) = $0 { wait } else { nil }
        }
    }

    public func perform(_ actions: [InputAction], on id: VirtualMachineID, frame: FrameID?) async throws {
        try await perform(.perform(actions, machine: id, frame: frame), "perform")
    }

    public func showWindow(of id: VirtualMachineID) async throws {
        try await perform(.showWindow(machine: id), "showWindow")
    }

    public func resizeDisplay(of machine: String, display: Int, width: Int, height: Int, scale: Int?) async throws
        -> DisplayResizeResult
    {
        let request = DaemonRequest.resizeDisplay(
            machine: machine, display: display, width: width, height: height, scale: scale)
        return try await send(request, "resizeDisplay") {
            if case .displayResize(let result) = $0 { result } else { nil }
        }
    }

    public func setSeamless(machine: String, on: Bool) async throws -> SeamlessState {
        try await send(.setSeamless(machine: machine, on: on), "setSeamless") {
            if case .seamless(let state) = $0 { state } else { nil }
        }
    }

    public func guest(_ request: GuestRequest, in id: VirtualMachineID) async throws -> GuestReply {
        try await send(.guest(request, machine: id), "guest") { if case .guest(let reply) = $0 { reply } else { nil } }
    }

    public func waitForGuestAgent(of id: VirtualMachineID, upTo wait: Duration) async throws -> GuestAgentWait {
        try await send(.waitForGuestAgent(id, wait: wait), "waitForGuestAgent") {
            if case .guestAgentWait(let wait) = $0 { wait } else { nil }
        }
    }

    public func signIn(_ machine: String, assumingLocked: Bool) async throws -> Verification {
        try await send(.signIn(machine: machine, assumingLocked: assumingLocked), "signIn") {
            if case .verification(let verification) = $0 { verification } else { nil }
        }
    }

    public func setPassword(_ password: String, of machine: String) async throws {
        try await perform(.setPassword(password, machine: machine), "setPassword")
    }

    public func sshEndpoint(of machine: String, user: String?, renewHostKey: Bool) async throws -> SSHEndpoint {
        try await send(.sshEndpoint(machine: machine, user: user, renewHostKey: renewHostKey), "sshEndpoint") {
            if case .sshEndpoint(let endpoint) = $0 { endpoint } else { nil }
        }
    }

    public func openGuestStream(of machine: String, port: UInt16) async throws -> FileHandle {
        let response = try await connection.send(.openGuestStream(machine: machine, port: port))
        guard case .guestStream = response.reply else { throw XPCTransportError.unexpectedReply("openGuestStream") }
        return try MessageEnvelope.socket(from: response.attachment?.object)
    }

    public func changeForwards(of machine: String, adding: [PortForward], removing: [PortForward.Key]) async throws
        -> [ForwardStatus]
    {
        try await send(.changeForwards(machine: machine, add: adding, remove: removing), "changeForwards") {
            if case .forwards(let statuses) = $0 { statuses } else { nil }
        }
    }

    public func templates() async throws -> [MachineTemplate] {
        try await send(.listTemplates, "listTemplates") {
            if case .templates(let templates) = $0 { templates } else { nil }
        }
    }

    public func latestRestoreImage() async throws -> RestoreImage {
        try await send(.latestRestoreImage, "latestRestoreImage") {
            if case .restoreImage(let image) = $0 { image } else { nil }
        }
    }

    public func library(includingSpace: Bool) async throws -> LibraryListing {
        try await send(.library(includingSpace: includingSpace), "library") {
            if case .library(let listing) = $0 { listing } else { nil }
        }
    }

    public func thumbnail(of machine: VirtualMachineID) async throws -> MachineThumbnail? {
        try await send(.thumbnail(machine), "thumbnail") {
            if case .thumbnail(let thumbnail) = $0 { .some(thumbnail) } else { nil }
        }
    }

    public func inspectInstallationFile(_ file: HandedFile, for template: String) async throws
        -> InstallationFileInfo
    {
        try await send(
            .inspectInstallationFile(template: template, name: file.name), "inspectInstallationFile", attaching: file
        ) { if case .installationFile(let info) = $0 { info } else { nil } }
    }

    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await send(.inspectDiskImage(name: file.name), "inspectDiskImage", attaching: file) {
            if case .diskImage(let info) = $0 { info } else { nil }
        }
    }

    public func surveyImport(_ source: HandedSource) async throws -> ImportSurvey {
        try await send(.surveyImport(HandedSourceShape(source)), "surveyImport", handing: source) {
            if case .importSurvey(let survey) = $0 { survey } else { nil }
        }
    }

    // `file` is open for writing.
    public func writePreparationDisc(into file: FileHandle) async throws {
        let handed = HandedFile(handle: file, name: AgentDisc.defaultSaveName)
        try await send(.writePreparationDisc, "writePreparationDisc", attaching: handed) {
            if case .done = $0 { () } else { nil }
        }
    }

    public func offeredChecksum(for url: URL) async throws -> URL? {
        try await send(.offeredChecksum(url), "offeredChecksum") {
            if case .offeredChecksum(let offered) = $0 { .some(offered) } else { nil }
        }
    }

    public func storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?
    ) async throws -> StorageEstimate {
        try await send(
            .storageEstimate(
                template: template, diskSize: diskSize, file: file, imageURL: imageURL, image: image, volume: volume),
            "storageEstimate"
        ) { if case .estimate(let estimate) = $0 { estimate } else { nil } }
    }

    public func cloneMachine(_ request: CloneRequest) async throws -> MachineDetails {
        try await send(.cloneMachine(request), "cloneMachine") {
            if case .machine(let machine) = $0 { machine } else { nil }
        }
    }

    public func makeTemplate(of machine: String) async throws -> MachineDetails {
        try await send(.makeTemplate(machine: machine), "makeTemplate") {
            if case .machine(let machine) = $0 { machine } else { nil }
        }
    }

    public func removeTemplate(of machine: String) async throws -> MachineDetails {
        try await send(.removeTemplate(machine: machine), "removeTemplate") {
            if case .machine(let machine) = $0 { machine } else { nil }
        }
    }

    public func startMachine(named name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        try await send(.startMachine(named: name, options: options), "startMachine") {
            if case .virtualMachine(let status) = $0 { status } else { nil }
        }
    }

    public func restartMachine(named name: String) async throws -> VirtualMachineStatus {
        try await send(.restartMachine(named: name), "restartMachine") {
            if case .virtualMachine(let status) = $0 { status } else { nil }
        }
    }

    public func deleteMachine(named name: String) async throws {
        try await perform(.deleteMachine(named: name), "deleteMachine")
    }

    public func setMachineBackups(included: Bool) async throws {
        try await perform(.setMachineBackups(included: included), "setMachineBackups")
    }

    public func createSnapshot(of machine: String, named name: String?, includingMemory: Bool, force: Bool)
        async throws -> SnapshotRecord
    {
        try await send(
            .createSnapshot(machine: machine, name: name, includingMemory: includingMemory, force: force),
            "createSnapshot"
        ) { if case .snapshot(let snapshot) = $0 { snapshot } else { nil } }
    }

    public func snapshotCodeSession(of machine: String, agent: CodingAgent) async throws -> SnapshotRecord {
        try await send(.snapshotCodeSession(machine: machine, agent: agent), "snapshotCodeSession") {
            if case .snapshot(let snapshot) = $0 { snapshot } else { nil }
        }
    }

    public func snapshots(of machine: String, includingReclaimableBytes: Bool) async throws -> [SnapshotDetails] {
        try await send(
            .listSnapshots(machine: machine, includingReclaimableBytes: includingReclaimableBytes), "listSnapshots"
        ) {
            if case .snapshots(let snapshots) = $0 { snapshots } else { nil }
        }
    }

    public func revert(_ machine: String, to snapshot: String) async throws -> RevertResult {
        try await send(.revertSnapshot(machine: machine, snapshot: snapshot), "revertSnapshot") {
            if case .reverted(let result) = $0 { result } else { nil }
        }
    }

    public func deleteSnapshot(_ snapshot: String, of machine: String, force: Bool) async throws {
        try await perform(.deleteSnapshot(machine: machine, snapshot: snapshot, force: force), "deleteSnapshot")
    }

    public func editSnapshot(_ snapshot: String, of machine: String, _ edit: SnapshotEdit) async throws
        -> SnapshotRecord
    {
        try await send(.editSnapshot(machine: machine, snapshot: snapshot, edit), "editSnapshot") {
            if case .snapshot(let snapshot) = $0 { snapshot } else { nil }
        }
    }

    public func snapshotScreen(_ snapshot: String, of machine: String) async throws -> Data? {
        try await send(.snapshotScreen(machine: machine, snapshot: snapshot), "snapshotScreen") {
            if case .screen(let png) = $0 { .some(png) } else { nil }
        }
    }

    public func resourceLimits(of machine: String) async throws -> ResourceLimits {
        try await send(.resourceLimits(machine: machine), "resourceLimits") {
            if case .resourceLimits(let limits) = $0 { limits } else { nil }
        }
    }

    public func log(_ source: MachineLogSource, of machine: String, limit: Int) async throws -> String {
        try await send(.log(source, machine: machine, limit: limit), "log") {
            if case .log(let text) = $0 { text } else { nil }
        }
    }

    public func events(after sequence: UInt64?, of machine: String?, waiting wait: Duration) async throws
        -> [VirtualMachineEvent]
    {
        try await send(.events(after: sequence, machine: machine, wait: wait), "events") {
            if case .events(let events) = $0 { events } else { nil }
        }
    }

    public func acquireControl(of machine: String, minutes: Int?, waiting wait: Duration) async throws -> MachineLease {
        try await send(.acquireControl(machine: machine, minutes: minutes, wait: wait), "acquireControl") {
            if case .lease(let lease?) = $0 { lease } else { nil }
        }
    }

    public func releaseControl(of machine: String) async throws {
        try await perform(.releaseControl(machine: machine), "releaseControl")
    }

    public func control(_ change: PersonControl, of machine: String) async throws -> MachineLease? {
        try await send(.personControl(change, machine: machine), "personControl") { reply -> MachineLease?? in
            if case .lease(let lease) = reply { .some(lease) } else { nil }
        }
    }

    public func undoAgentSession(of machine: String, expecting snapshot: SnapshotRecord.ID) async throws
        -> RevertResult
    {
        try await send(.undoAgentSession(machine: machine, expecting: snapshot), "undoAgentSession") {
            if case .reverted(let result) = $0 { result } else { nil }
        }
    }

    public func permissions() async throws -> AgentPermissions {
        try await send(.permissions, "permissions") {
            if case .permissions(let permissions) = $0 { permissions } else { nil }
        }
    }

    public func grant(_ request: GrantRequest) async throws -> PermissionGrant {
        try await send(.grant(request), "grant") { if case .grant(let grant) = $0 { grant } else { nil } }
    }

    public func revoke(_ request: RevokeRequest) async throws -> Int {
        try await send(.revoke(request), "revoke") { if case .count(let count) = $0 { count } else { nil } }
    }

    public func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions {
        try await send(.setClientProfile(request), "setClientProfile") {
            if case .permissions(let permissions) = $0 { permissions } else { nil }
        }
    }

    public func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        try await send(.approvals(after: sequence, wait: wait), "approvals") {
            if case .approvals(let approvals) = $0 { approvals } else { nil }
        }
    }

    public func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
        try await perform(.answerApproval(id, answer), "answerApproval")
    }

    public func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome {
        try await send(.waitForApproval(id, wait: wait), "waitForApproval") {
            if case .approvalOutcome(let outcome) = $0 { outcome } else { nil }
        }
    }

    public func machineAccess() async throws -> [MachineAccess] {
        try await send(.machineAccess, "machineAccess") { if case .access(let access) = $0 { access } else { nil } }
    }

    public func startJob(_ request: JobRequest, media: HandedSource?) async throws -> JobStatus {
        try await send(.startJob(request, source: media.map(HandedSourceShape.init)), "startJob", handing: media) {
            if case .job(let status) = $0 { status } else { nil }
        }
    }

    public func job(_ id: JobID, waiting wait: Duration) async throws -> JobStatus {
        try await send(.job(id, wait: wait), "job") { if case .job(let status) = $0 { status } else { nil } }
    }

    public func jobOutput(
        _ id: JobID, stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration
    )
        async throws -> GuestOutputChunk
    {
        try await send(.jobOutput(id, stream: stream, offset: offset, length: length, wait: wait), "jobOutput") {
            if case .output(let chunk) = $0 { chunk } else { nil }
        }
    }

    public func cancelJob(_ id: JobID) async throws {
        try await perform(.cancelJob(id), "cancelJob")
    }

    public func jobs() async throws -> [JobStatus] {
        try await send(.listJobs, "listJobs") { if case .jobs(let jobs) = $0 { jobs } else { nil } }
    }
}

extension XPCVirtualMachineService: CredentialService {
    public func credentials() async throws -> [CredentialSummary] {
        try await send(.credentials, "credentials") { if case .credentials(let list) = $0 { list } else { nil } }
    }

    public func addCredential(_ request: CredentialRequest, value: Data) async throws -> CredentialSummary {
        try await credential(.addCredential(request, value: value), "addCredential")
    }

    public func changeCredential(named name: String, _ change: CredentialChange, value: Data?) async throws
        -> CredentialSummary
    {
        try await credential(.changeCredential(name: name, change, value: value), "changeCredential")
    }

    public func removeCredential(named name: String) async throws -> CredentialSummary {
        try await credential(.removeCredential(name: name), "removeCredential")
    }

    public func grantCredential(_ request: CredentialGrantRequest) async throws -> CredentialSummary {
        try await credential(.grantCredential(request), "grantCredential")
    }

    public func revokeCredential(named name: String, from machines: CredentialRevocation) async throws
        -> CredentialSummary
    {
        try await credential(.revokeCredential(name: name, from: machines), "revokeCredential")
    }

    public func trustCredentialAuthority(on machine: String, remove: Bool) async throws -> GuestTrustState {
        try await send(.trustCredentialAuthority(machine: machine, remove: remove), "trustCredentialAuthority") {
            if case .credentialTrust(let state) = $0 { state } else { nil }
        }
    }

    private func credential(_ request: DaemonRequest, _ operation: String) async throws -> CredentialSummary {
        try await send(request, operation) { if case .credential(let summary) = $0 { summary } else { nil } }
    }
}

// The edition osmatesd decided, for the app, the command line and MCP (ADR-0164 point 3).
extension XPCVirtualMachineService: EditionSource {
    public func entitlement() async throws -> Entitlement {
        try await send(.edition, "edition") { if case .edition(let entitlement) = $0 { entitlement } else { nil } }
    }
}

// This Mac's account as osmatesd holds it, for the app and the command line.
extension XPCVirtualMachineService: AccountService {
    public func accountStatus() async throws -> AccountStatus {
        try await send(.account, "account") { if case .account(let status) = $0 { status } else { nil } }
    }

    public func beginBrowserSignIn() async throws -> AccountBrowserSignIn {
        try await send(.beginBrowserSignIn, "beginBrowserSignIn") {
            if case .accountBrowserSignIn(let signIn) = $0 { signIn } else { nil }
        }
    }

    public func finishBrowserSignIn(_ flow: AccountFlowID, callback: URL) async throws -> AccountStatus {
        try await send(.finishBrowserSignIn(flow: flow, callback: callback), "finishBrowserSignIn") {
            if case .account(let status) = $0 { status } else { nil }
        }
    }

    public func beginDeviceCode() async throws -> AccountDeviceCode {
        try await send(.beginDeviceCode, "beginDeviceCode") {
            if case .accountDeviceCode(let code) = $0 { code } else { nil }
        }
    }

    public func deviceCodeOutcome(_ flow: AccountFlowID, waitingUpTo wait: Duration) async throws
        -> AccountDeviceCodeOutcome
    {
        try await send(.deviceCodeOutcome(flow: flow, wait: wait), "deviceCodeOutcome") {
            if case .accountDeviceCodeOutcome(let outcome) = $0 { outcome } else { nil }
        }
    }

    public func cancelSignIn(_ flow: AccountFlowID) async throws {
        try await perform(.cancelSignIn(flow: flow), "cancelSignIn")
    }

    public func signOut(removingThisMac: Bool) async throws -> AccountStatus {
        try await send(.signOutAccount(removeThisMac: removingThisMac), "signOutAccount") {
            if case .account(let status) = $0 { status } else { nil }
        }
    }

    public func macs() async throws -> [AccountMac] {
        try await send(.accountMacs, "accountMacs") { if case .accountMacs(let macs) = $0 { macs } else { nil } }
    }

    public func removeMac(_ id: AccountMacID) async throws {
        try await perform(.removeAccountMac(id), "removeAccountMac")
    }

    public func refresh() async throws -> AccountStatus {
        try await send(.refreshAccount, "refreshAccount") { if case .account(let status) = $0 { status } else { nil } }
    }

    public func importFile(_ file: Data) async throws -> AccountStatus {
        try await send(.importAccountFile(file), "importAccountFile") {
            if case .account(let status) = $0 { status } else { nil }
        }
    }
}

// The report to the organization's team, read-only, for the app and the command line (ADR-0239).
extension XPCVirtualMachineService: TeamMacReportReading {
    public func teamReport() async throws -> TeamMacReportView {
        try await send(.teamReport, "teamReport") { if case .teamReport(let view) = $0 { view } else { nil } }
    }
}

// What the organization set, as osmatesd reads it, for the app, the command line and MCP (ADR-0195).
extension XPCVirtualMachineService: ManagedPolicySource {
    public func managedPolicy() async throws -> ManagedPolicy {
        try await send(.managedPolicy, "managedPolicy") {
            if case .managedPolicy(let policy) = $0 { policy } else { nil }
        }
    }
}

// The organization's images, which osmatesd lists with the logins the client read (ADR-0197).
extension XPCVirtualMachineService: OrganizationImageService {
    public func imageRepositories() async throws -> ImageRepositoryList {
        try await send(.imageRepositories, "imageRepositories") {
            if case .imageRepositories(let list) = $0 { list } else { nil }
        }
    }

    public func setImageRepositories(_ repositories: [RegistryReference]) async throws -> ImageRepositoryList {
        try await send(.setImageRepositories(repositories), "setImageRepositories") {
            if case .imageRepositories(let list) = $0 { list } else { nil }
        }
    }

    public func organizationImages(credentials: [String: RegistryCredential]) async throws
        -> OrganizationImageListing
    {
        try await send(.organizationImages(credentials: credentials), "organizationImages") {
            if case .organizationImages(let listing) = $0 { listing } else { nil }
        }
    }
}

// The person's runner pools, which osmatesd keeps filled (ADR-0184).
extension XPCVirtualMachineService: CIRunnerService {
    public func ciRunners() async throws -> [CIRunnerPoolStatus] {
        try await send(.ciRunners, "ciRunners") { if case .ciRunners(let pools) = $0 { pools } else { nil } }
    }

    public func addCIRunner(_ pool: CIRunnerPool) async throws -> CIRunnerPoolStatus {
        try await send(.addCIRunner(pool), "addCIRunner") { if case .ciRunner(let status) = $0 { status } else { nil } }
    }

    public func removeCIRunner(named name: String) async throws -> CIRunnerPoolStatus {
        try await send(.removeCIRunner(name: name), "removeCIRunner") {
            if case .ciRunner(let status) = $0 { status } else { nil }
        }
    }
}

extension XPCVirtualMachineService: AuditService {
    public func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
        try await send(.auditRecords(query), "auditRecords") { if case .auditPage(let page) = $0 { page } else { nil } }
    }

    public func auditMachines() async throws -> [AuditedMachine] {
        try await send(.auditMachines, "auditMachines") {
            if case .auditMachines(let machines) = $0 { machines } else { nil }
        }
    }

    public func verifyAudit() async throws -> AuditVerification {
        try await send(.verifyAudit, "verifyAudit") {
            if case .auditVerification(let verification) = $0 { verification } else { nil }
        }
    }
}

extension XPCVirtualMachineService: AuditExportService {
    public func auditExportSchedule() async throws -> AuditExportScheduleStatus {
        try await send(.auditExportSchedule, "auditExportSchedule") {
            if case .auditExportSchedule(let status) = $0 { status } else { nil }
        }
    }

    public func changeAuditExportSchedule(_ change: AuditExportChange) async throws -> AuditExportScheduleStatus {
        try await send(.changeAuditExportSchedule(change), "changeAuditExportSchedule") {
            if case .auditExportSchedule(let status) = $0 { status } else { nil }
        }
    }
}

extension XPCVirtualMachineService: RecordingService {
    public func recordings(machine: String?) async throws -> [RecordingSummary] {
        try await send(.recordings(machine: machine), "recordings") {
            if case .recordings(let recordings) = $0 { recordings } else { nil }
        }
    }

    public func recordingIndex(_ query: RecordingIndexQuery) async throws -> RecordingIndexPage {
        try await send(.recordingIndex(query), "recordingIndex") {
            if case .recordingIndex(let page) = $0 { page } else { nil }
        }
    }
}

extension XPCVirtualMachineService: DaemonLog {
    public func daemonLog(since date: Date, limit: Int) async throws -> String {
        try await send(.daemonLog(since: date, limit: limit), "daemonLog") {
            if case .log(let text) = $0 { text } else { nil }
        }
    }
}

extension XPCVirtualMachineService: NoticeService {
    public func notices(after sequence: UInt64?, waiting wait: Duration, delivering: Bool) async throws -> NoticePage {
        try await send(.notices(after: sequence, wait: wait, delivering: delivering), "notices") {
            if case .notices(let page) = $0 { page } else { nil }
        }
    }

    public func handleNotice(_ id: NoticeID, sequence: UInt64) async throws {
        try await perform(.handleNotice(id, sequence: sequence), "handleNotice")
    }
}

extension XPCVirtualMachineService: RemoteService {
    public func remoteStatus() async throws -> RemoteStatus {
        try await send(.remoteStatus, "remoteStatus") { if case .remoteStatus(let status) = $0 { status } else { nil } }
    }

    public func changeRemoteSettings(_ change: RemoteSettingsChange) async throws -> RemoteStatus {
        try await send(.changeRemoteSettings(change), "changeRemoteSettings") {
            if case .remoteStatus(let status) = $0 { status } else { nil }
        }
    }

    public func remoteTokens() async throws -> [RemoteToken] {
        try await send(.remoteTokens, "remoteTokens") { if case .remoteTokens(let tokens) = $0 { tokens } else { nil } }
    }

    public func createRemoteToken(_ request: RemoteTokenRequest) async throws -> RemoteTokenCreated {
        try await send(.createRemoteToken(request), "createRemoteToken") {
            if case .remoteTokenCreated(let created) = $0 { created } else { nil }
        }
    }

    public func revokeRemoteToken(_ name: String) async throws {
        try await perform(.revokeRemoteToken(name), "revokeRemoteToken")
    }

    public func remoteConnections() async throws -> [RemoteConnection] {
        try await send(.remoteConnections, "remoteConnections") {
            if case .remoteConnections(let connections) = $0 { connections } else { nil }
        }
    }
}

// osmates-remoted's requests on its own session (ADR-0150 point 3).
extension XPCVirtualMachineService: RemoteHelperService {
    public func helperHello(_ hello: RemoteHelperHello) async throws -> RemoteHelperState {
        try await send(.remoteHello(hello), "remoteHello") {
            if case .remoteHelper(let state) = $0 { state } else { nil }
        }
    }

    public func helperState(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteHelperState {
        try await send(.remoteHelperState(after: sequence, wait: wait), "remoteHelperState") {
            if case .remoteHelper(let state) = $0 { state } else { nil }
        }
    }

    public func handOff(_ sessions: [RemoteDetachedSession]) async throws {
        let build = connection.build
        _ = try await connection.sendBootstrap(
            { XPCDictionaryBox(dictionary: BootstrapMessages.remoteHandoff(sessions, build: build)) },
            BootstrapMessages.identityReply)
    }

    public func endRemoteSession(_ id: RemoteSessionID) async throws {
        try await perform(.endRemoteSession(id), "endRemoteSession")
    }

    public func checkRemoteToken(_ token: RemoteTokenDigest) async throws {
        try await perform(.checkRemoteToken(token), "checkRemoteToken")
    }
}

// The person's paired Macs and the pairing window, from the app and the command line (ADR-0151).
extension XPCVirtualMachineService: RemoteDeviceService, RemoteMacConnector {
    public func remoteDevices() async throws -> RemoteDevices {
        try await send(.remoteDevices, "remoteDevices") {
            if case .remoteDevices(let devices) = $0 { devices } else { nil }
        }
    }

    public func unpairDevice(_ name: String) async throws -> DeviceReference {
        try await send(.unpairDevice(name), "unpairDevice") {
            if case .deviceReference(let device) = $0 { device } else { nil }
        }
    }

    public func openPairingWindow() async throws -> PairingStatus {
        try await send(.openPairingWindow, "openPairingWindow") {
            if case .pairingStatus(let status) = $0 { status } else { nil }
        }
    }

    public func pairingStatus(after sequence: UInt64?, waiting wait: Duration) async throws -> PairingStatus {
        try await send(.pairingStatus(after: sequence, wait: wait), "pairingStatus") {
            if case .pairingStatus(let status) = $0 { status } else { nil }
        }
    }

    public func typePairingCode(_ code: String) async throws -> PairingTyped {
        try await send(.typePairingCode(code), "typePairingCode") {
            if case .pairingTyped(let typed) = $0 { typed } else { nil }
        }
    }

    public func closePairingWindow() async throws {
        try await perform(.closePairingWindow, "closePairingWindow")
    }

    public func allowDeviceKey() async throws -> RemoteStatus {
        try await send(.allowDeviceKey, "allowDeviceKey") {
            if case .remoteStatus(let status) = $0 { status } else { nil }
        }
    }

    public func renewDeviceKey() async throws -> DeviceKeyRenewal {
        try await send(.renewDeviceKey, "renewDeviceKey") {
            if case .deviceKeyRenewed(let renewal) = $0 { renewal } else { nil }
        }
    }

    // The socket comes as the reply's attachment, refused unless it is one (ADR-0084 point 10).
    public func connectRemoteMac(_ request: RemoteMacRequest) async throws -> (
        connection: RemoteMacConnection, socket: FileHandle
    ) {
        let response = try await connection.send(.connectRemoteMac(request))
        switch response.reply {
        case .remoteMacConnection(let connected):
            return (connected, try MessageEnvelope.socket(from: response.attachment?.object))
        case .failure(let error):
            throw error
        case .rejected(let reason):
            throw XPCTransportError.rejected(reason)
        default:
            throw XPCTransportError.unexpectedReply("connectRemoteMac")
        }
    }
}

// osmates-remoted's side of This Network, on its own session (ADR-0151 point 5).
extension XPCVirtualMachineService: RemoteDeviceHelperService, RemoteDeviceRequests {
    public func reportNetwork(_ state: RemoteNetworkState) async throws {
        try await perform(.reportRemoteNetwork(state), "reportRemoteNetwork")
    }

    public func deviceKeyDone(_ request: DeviceKeyRequest, _ outcome: DeviceKeyOutcome) async throws {
        try await perform(.deviceKeyDone(request, outcome), "deviceKeyDone")
    }

    public func askPairing(_ ask: PairingAsk) async throws -> PairingAnswer {
        try await send(.askPairing(ask), "askPairing") {
            if case .pairingAnswer(let answer) = $0 { answer } else { nil }
        }
    }

    public func pairingAskEnded(_ fingerprint: DeviceFingerprint) async throws {
        try await perform(.pairingAskEnded(fingerprint), "pairingAskEnded")
    }

    public func forgetPairedMac(_ fingerprint: DeviceFingerprint) async throws {
        try await perform(.forgetPairedMac(fingerprint), "forgetPairedMac")
    }

    public func rememberRemoteMac(_ mac: RemoteMac) async throws -> RemoteMac {
        try await send(.rememberRemoteMac(mac), "rememberRemoteMac") {
            if case .remoteMac(let kept) = $0 { kept } else { nil }
        }
    }

    public func dialed(_ dial: RemoteDialID, _ outcome: RemoteDialOutcome, socket: FileHandle?) async throws {
        let attachment = try socket.map { XPCObject(try MessageEnvelope.attachment(for: $0)) }
        let reply = try await connection.send(.remoteDialed(dial, outcome), attachment: attachment).reply
        switch reply {
        case .done: return
        case .failure(let error): throw error
        case .rejected(let reason): throw XPCTransportError.rejected(reason)
        default: throw XPCTransportError.unexpectedReply("remoteDialed")
        }
    }

    public func deviceConnection(
        _ device: RemoteDeviceID, route: DeviceProtocol.Route, address: String, opened: Bool
    ) async throws -> DeviceReference {
        try await send(
            .deviceConnection(device, route: route, address: address, opened: opened), "deviceConnection"
        ) {
            if case .deviceReference(let reference) = $0 { reference } else { nil }
        }
    }

    public func machines(as device: RemoteDeviceID) async throws -> [RemoteMachine] {
        try await send(.asDevice(device, .library(includingSpace: false)), "asDevice") {
            if case .library(let listing) = $0 { listing.machines.map(RemoteMachine.init) } else { nil }
        }
    }

    public func questions(as device: RemoteDeviceID, after sequence: UInt64?, waiting wait: Duration) async throws
        -> [ApprovalRequest]
    {
        try await send(.asDevice(device, .approvals(after: sequence, wait: wait)), "asDevice") {
            if case .approvals(let questions) = $0 { questions } else { nil }
        }
    }

    public func answer(_ question: ApprovalID, with answer: ApprovalAnswer, as device: RemoteDeviceID) async throws {
        try await perform(.asDevice(device, .answerApproval(question, answer)), "asDevice")
    }

    public func signIn(_ machine: String, assumingLocked: Bool, as device: RemoteDeviceID) async throws
        -> Verification
    {
        try await send(.asDevice(device, .signIn(machine: machine, assumingLocked: assumingLocked)), "asDevice") {
            if case .verification(let verification) = $0 { verification } else { nil }
        }
    }

    public func control(_ change: PersonControl, of machine: String, as device: RemoteDeviceID) async throws {
        _ = try await send(.asDevice(device, .personControl(change, machine: machine)), "asDevice") {
            reply -> MachineLease?? in
            if case .lease(let lease) = reply { .some(lease) } else { nil }
        }
    }

    public func sessionUndo(of machine: String, as device: RemoteDeviceID) async throws -> RemoteSessionUndo? {
        try await send(.asDevice(device, .sessionUndo(machine: machine)), "asDevice") {
            reply -> RemoteSessionUndo?? in
            if case .sessionUndo(let undo) = reply { .some(undo) } else { nil }
        }
    }

    public func undoAgentSession(of machine: String, expecting snapshot: UUID, as device: RemoteDeviceID)
        async throws
    {
        _ = try await send(.asDevice(device, .undoAgentSession(machine: machine, expecting: snapshot)), "asDevice") {
            if case .reverted(let result) = $0 { result } else { nil }
        }
    }

    // A stop names the machine by its id; a name is looked up in the device's listing.
    public func power(_ action: RemoteMachinePower, of machine: String, as device: RemoteDeviceID) async throws {
        let request: DaemonRequest
        switch action {
        case .start:
            request = .startMachine(named: machine, options: StartOptions(opensWindow: false))
        case .suspend:
            request = .suspendMachine(named: machine)
        case .shutDown:
            var id = VirtualMachineID(machine)
            if id == nil {
                id = try await machines(as: device).first { $0.name == machine }?.id
            }
            guard let id else { throw ServiceError.noSuchMachine(machine) }
            request = .stop(id, force: false, workspace: .take, discardingMemory: false)
        }
        _ = try await send(.asDevice(device, request), "asDevice") { reply -> Bool? in
            switch reply {
            case .virtualMachine, .stopped: true
            default: nil
            }
        }
    }
}

extension XPCVirtualMachineService: RemoteViewersService {
    public func remoteViewers(after sequence: UInt64?, waiting wait: Duration) async throws -> RemoteViewers {
        try await send(.remoteViewers(after: sequence, wait: wait), "remoteViewers") {
            if case .remoteViewers(let viewers) = $0 { viewers } else { nil }
        }
    }
}

// A machine's view for a device: the worker's socket, which osmatesd hands on (ADR-0174 point 1).
extension XPCVirtualMachineService: RemoteViewOpener {
    public func openView(of machine: String, as device: RemoteDeviceID) async throws -> FileHandle {
        let response = try await connection.send(.asDevice(device, .openRemoteView(machine: machine)))
        guard case .remoteView = response.reply else { throw XPCTransportError.unexpectedReply("openRemoteView") }
        return try MessageEnvelope.socket(from: response.attachment?.object)
    }
}

// The browser at this Mac's tailnet name: the person's link, and osmates-remoted's passkeys and subscriptions (ADR-0174).
extension XPCVirtualMachineService: RemotePasskeyService, RemotePasskeyHelperService {
    public func invitePasskey() async throws -> PasskeyInvite {
        try await send(.invitePasskey, "invitePasskey") {
            if case .passkeyInvite(let invite) = $0 { invite } else { nil }
        }
    }

    public func reportTailnet(_ state: TailnetState) async throws {
        try await perform(.reportTailnet(state), "reportTailnet")
    }

    public func registerPasskey(_ registration: PasskeyRegistration) async throws -> DeviceReference {
        try await send(.registerPasskey(registration), "registerPasskey") {
            if case .deviceReference(let reference) = $0 { reference } else { nil }
        }
    }

    public func passkeySignedIn(_ passkey: RemoteDeviceID, signCount: UInt32) async throws -> DeviceReference {
        try await send(.passkeySignedIn(passkey, signCount: signCount), "passkeySignedIn") {
            if case .deviceReference(let reference) = $0 { reference } else { nil }
        }
    }

    public func addPushSubscription(_ subscription: PushSubscription, for passkey: RemoteDeviceID) async throws {
        try await perform(.addPushSubscription(passkey, subscription), "addPushSubscription")
    }

    public func removePushSubscription(_ endpoint: String, for passkey: RemoteDeviceID) async throws {
        try await perform(.removePushSubscription(passkey, endpoint: endpoint), "removePushSubscription")
    }
}

extension XPCVirtualMachineService: CloudClientService, CloudClientHelperService {
    public func cloudGrants() async throws -> [CloudGrant] {
        try await send(.cloudGrants, "cloudGrants") {
            if case .cloudGrants(let grants) = $0 { grants } else { nil }
        }
    }

    public func revokeCloudGrant(_ id: CloudGrantID) async throws {
        try await perform(.revokeCloudGrant(id), "revokeCloudGrant")
    }

    public func cloudConsents(after sequence: UInt64?, waiting wait: Duration) async throws -> CloudConsents {
        try await send(.cloudConsents(after: sequence, wait: wait), "cloudConsents") {
            if case .cloudConsents(let consents) = $0 { consents } else { nil }
        }
    }

    public func answerCloudConsent(_ id: CloudConsentID, allow: Bool) async throws {
        try await perform(.answerCloudConsent(id, allow: allow), "answerCloudConsent")
    }

    public func reportCloud(_ state: CloudState) async throws {
        try await perform(.reportCloud(state), "reportCloud")
    }

    public func recordFunnel(_ record: FunnelRecord?) async throws {
        try await perform(.recordFunnel(record), "recordFunnel")
    }

    public func registerCloudClient(_ registration: CloudRegistration) async throws -> CloudRegistered {
        try await send(.registerCloudClient(registration), "registerCloudClient") {
            if case .cloudRegistered(let registered) = $0 { registered } else { nil }
        }
    }

    public func cloudClient(_ id: String) async throws -> CloudClientRecord? {
        try await send(.cloudClient(id), "cloudClient") {
            if case .cloudClient(let client) = $0 { .some(client) } else { nil }
        }
    }

    public func requestCloudConsent(_ request: CloudConsentRequest) async throws -> String {
        try await send(.requestCloudConsent(request), "requestCloudConsent") {
            if case .cloudCode(let code) = $0 { code } else { nil }
        }
    }

    public func cloudToken(_ request: CloudTokenRequest) async throws -> CloudTokenOutcome {
        try await send(.cloudToken(request), "cloudToken") {
            if case .cloudToken(let outcome) = $0 { outcome } else { nil }
        }
    }

    public func checkCloudToken(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        try await send(.checkCloudToken(token), "checkCloudToken") {
            if case .cloudAccess(let access) = $0 { access } else { nil }
        }
    }
}

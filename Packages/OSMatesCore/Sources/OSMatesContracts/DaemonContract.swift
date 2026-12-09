import Foundation
import OSMatesApplication
import OSMatesDomain

// Two builds share only the bootstrap of ADR-0093; every other message is read only by a process of the sender's build.
public enum DaemonContract {
    // osmatesd's own signing identifier, which its clients require of its running process.
    public static let daemonIdentifier = UpdateBootstrap.daemonIdentifier
}

// One Mach service for each of OSMates' programs, which takes only that program's signature, so that osmatesd knows
// who sends each request (ADR-0077 point 1). The login job is osmatesd's own program (ADR-0123 point 6). Remote's
// helper has its service before it serves anything, which refuses every request (ADR-0093 point 4).
public enum PeerRole: String, Codable, Hashable, Sendable, CaseIterable {
    case app
    case commandLine
    case worker
    case login
    case remote

    // MachServices in OSMatesDaemon/com.osmates.OSMates.Daemon.plist; part of the bootstrap (ADR-0093 point 4).
    public var machServiceName: String {
        switch self {
        case .app: UpdateBootstrap.appService
        case .commandLine: UpdateBootstrap.commandLineService
        case .worker: UpdateBootstrap.workerService
        case .login: UpdateBootstrap.loginService
        case .remote: UpdateBootstrap.remoteService
        }
    }

    public var signingIdentifier: String {
        switch self {
        case .app: UpdateBootstrap.appIdentifier
        case .commandLine: UpdateBootstrap.commandLineIdentifier
        case .worker: UpdateBootstrap.workerIdentifier
        case .login: UpdateBootstrap.daemonIdentifier
        case .remote: UpdateBootstrap.remoteIdentifier
        }
    }

    // A job definition registered before these services lacks them until it is registered again; osmatesd serves the
    // others (ADR-0123 point 6).
    public var mayBeUnserved: Bool {
        [.login, .remote].contains(self)
    }
}

// Who a request comes from: a program by its service, and an agent's session, a command-line session that opened one.
public enum DaemonCaller: String, Hashable, Sendable, CaseIterable {
    case app
    case person
    case worker
    case agent
    case login
    // Remote's helper, which no request takes until it serves something.
    case remote
    // A paired Mac's request that the helper carries, served as the person within limits (ADR-0151 point 7).
    case device

    public init(_ role: PeerRole) {
        switch role {
        case .app: self = .app
        case .commandLine: self = .person
        case .worker: self = .worker
        case .login: self = .login
        case .remote: self = .remote
        }
    }
}

// The first group serves VirtualMachineService, the second JobService, the third WorkerCoordinator.
public indirect enum DaemonRequest: Codable, Equatable, Sendable {
    case status
    case start(VirtualMachineSpec)
    // An ephemeral machine with a workspace takes its diff first unless `workspace` says otherwise (ADR-0082). A
    // suspended machine stops only with its memory discarded (ADR-0064).
    case stop(VirtualMachineID, force: Bool, workspace: WorkspaceAtStop, discardingMemory: Bool)
    case suspendMachine(named: String)
    case pause(VirtualMachineID)
    case resume(VirtualMachineID)
    case listVirtualMachines
    // What the bundle and snapshots take only when asked (ADR-0124).
    case info(machine: String, includingSpace: Bool)
    case changeSetting(MachineSettingChange, machine: String)
    case remountShares(machine: String)
    // The person's switch that cuts what a machine reaches (ADR-0243).
    case isolate(machine: String, network: IsolationNetwork)
    // A machine's USB devices, and the device an attach or a detach names (ADR-0191).
    case usbDevices(machine: String)
    case attachUSB(USBDeviceSelector, machine: String)
    case detachUSB(USBDeviceSelector, machine: String)
    // Displays count from 0 (ADR-0188).
    case screenshot(VirtualMachineID, display: Int)
    case displayState(VirtualMachineID, display: Int)
    case waitForDisplay(VirtualMachineID, display: Int, until: DisplayCondition, timeout: Duration)
    // A frame keeps pointer actions to its epoch (ADR-0108).
    case perform([InputAction], machine: VirtualMachineID, frame: FrameID?)
    case showWindow(machine: VirtualMachineID)
    case resizeDisplay(machine: String, display: Int, width: Int, height: Int, scale: Int?)
    // A Windows machine's apps in Mac windows of their own (ADR-0249 point 2).
    case setSeamless(machine: String, on: Bool)
    case guest(GuestRequest, machine: VirtualMachineID)
    case waitForGuestAgent(VirtualMachineID, wait: Duration)
    case signIn(machine: String, assumingLocked: Bool)
    case setPassword(String, machine: String)
    case sshEndpoint(machine: String, user: String?, renewHostKey: Bool)
    // The reply carries the stream's socket as its attachment (ADR-0084).
    case openGuestStream(machine: String, port: UInt16)
    case changeForwards(machine: String, add: [PortForward], remove: [PortForward.Key])
    case listTemplates
    case latestRestoreImage
    case library(includingSpace: Bool)
    case thumbnail(VirtualMachineID)
    // The file travels as the message's attachment, a descriptor; `name` is the one it shows the person (ADR-0047).
    case inspectInstallationFile(template: String, name: String)
    // A disk image the client hands over, as the attachment; the checksum file beside an image's URL (ADR-0090).
    case inspectDiskImage(name: String)
    case offeredChecksum(URL)
    // On the volume a creation would go on (ADR-0159).
    case storageEstimate(
        template: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL?, image: DiskImageInfo?,
        volume: String?)
    case cloneMachine(CloneRequest)
    // The person's, from the app or the command line (ADR-0161).
    case makeTemplate(machine: String)
    case removeTemplate(machine: String)
    case startMachine(named: String, options: StartOptions)
    // The person's restart, which applies a policy that waits for it (ADR-0086 decision 5).
    case restartMachine(named: String)
    case deleteMachine(named: String)
    // The person's backup setting, for every machine bundle (ADR-0124).
    case setMachineBackups(included: Bool)
    case createSnapshot(machine: String, name: String?, includingMemory: Bool, force: Bool = false)
    // The person's command line, as `osmates code` opens a session (ADR-0163).
    case snapshotCodeSession(machine: String, agent: CodingAgent)
    case listSnapshots(machine: String, includingReclaimableBytes: Bool)
    case revertSnapshot(machine: String, snapshot: String)
    case deleteSnapshot(machine: String, snapshot: String, force: Bool = false)
    case editSnapshot(machine: String, snapshot: String, SnapshotEdit)
    case snapshotScreen(machine: String, snapshot: String)
    case resourceLimits(machine: String)
    case log(MachineLogSource, machine: String, limit: Int)
    case events(after: UInt64?, machine: String?, wait: Duration)

    // With `source`, the handed files travel as the message's attachment, an array of descriptors in its files' order
    // (ADR-0047, ADR-0117).
    case startJob(JobRequest, source: HandedSourceShape?)
    // Another app's machine, read before anything is recorded; and the OSMATES disc into a file the client opened for
    // writing, its attachment (ADR-0117).
    case surveyImport(HandedSourceShape)
    case writePreparationDisc
    case job(JobID, wait: Duration)
    case jobOutput(JobID, stream: GuestOutputStream, offset: UInt64, length: Int, wait: Duration)
    case cancelJob(JobID)
    case listJobs

    case checkIn(VirtualMachineID, worker: Int32)
    case rejoin(MachineAssignment, state: VirtualMachineState, worker: Int32)
    case report(WorkerReport, machine: VirtualMachineID)
    case reportProgress(Double, machine: VirtualMachineID)
    case reportStep(CreationStep, worker: Int32, machine: VirtualMachineID)
    case reportSetUp(MacOSLocale.NotSet, worker: Int32, machine: VirtualMachineID)
    case record(VirtualMachineEvent.Kind, machine: VirtualMachineID)
    // A program's request in the guest, which only the machine's current worker relays (ADR-0131).
    case guestAsks(GuestHostCall, worker: Int32, machine: VirtualMachineID)
    // The machine's credential routes, with the address its guest reaches the Mac at, and a flow its filter connected
    // to the machine's listener from `sourcePort` (ADR-0160).
    case credentialRoutes(gateway: IPAddress, worker: Int32, machine: VirtualMachineID)
    case admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, machine: VirtualMachineID)
    // A view osmatesd opened ended in the worker, which the trail records by its device (ADR-0174).
    case remoteViewEnded(UUID, RemoteViewEnd, worker: Int32, machine: VirtualMachineID)
    // The guest's apps, an icon osmatesd asked for, and a launcher to open, from the machine's worker (ADR-0249 points
    // 12 and 13).
    case launcherApps(machine: VirtualMachineID, apps: [GuestApp], digest: String)
    case launcherIcon(machine: VirtualMachineID, icon: String, pixels: Data)
    case openLauncher(machine: VirtualMachineID, app: String)

    // The first message of every session of `osmates mcp` and `osmates agent` (ADR-0077 point 1, ADR-0143).
    case openAgentSession(AgentSessionHello)
    case machineAccess
    case acquireControl(machine: String, minutes: Int?, wait: Duration)
    case releaseControl(machine: String)
    case personControl(PersonControl, machine: String)
    // The session snapshot the person confirmed, which osmatesd reverts to only while it is the latest.
    case undoAgentSession(machine: String, expecting: SnapshotRecord.ID)
    case approvals(after: UInt64?, wait: Duration)
    case answerApproval(ApprovalID, ApprovalAnswer)
    case waitForApproval(ApprovalID, wait: Duration)
    case permissions
    case grant(GrantRequest)
    case revoke(RevokeRequest)
    // The person's bound on a client's sessions; the reply is `.permissions` (ADR-0143).
    case setClientProfile(ClientProfileRequest)

    // The machines an update marked, as this osmatesd brings them back (ADR-0093 point 10).
    case bringBackStatus

    // The audit trail, for the app and the command line only (ADR-0098 point 10).
    case auditRecords(AuditQuery)
    case auditMachines
    case verifyAudit
    // The daily export of the trail into a folder, the person's or the organization's (ADR-0196).
    case auditExportSchedule
    case changeAuditExportSchedule(AuditExportChange)

    // Agents' sessions' recordings, for the app and the command line only (ADR-0101 point 14).
    case recordings(machine: String?)
    case recordingIndex(RecordingIndexQuery)

    // osmatesd's own entries since a date, for diagnostics on an account that cannot read the unified log (ADR-0100
    // point 17); the reply is `.log`.
    case daemonLog(since: Date, limit: Int)

    // The person's notices, which only the app follows and posts (ADR-0110 point 2).
    case notices(after: UInt64?, wait: Duration, delivering: Bool)
    case handleNotice(NoticeID, sequence: UInt64)

    // The login job's one request, answered once osmatesd took it (ADR-0123 point 6).
    case startAtLogin

    // osmates-remoted's own session: its start, the state it follows, and the sessions it ends (ADR-0150 point 3).
    case remoteHello(RemoteHelperHello)
    case remoteHelperState(after: UInt64?, wait: Duration)
    case endRemoteSession(RemoteSessionID)
    // Whether osmatesd still takes a token whose session is gone (ADR-0150 point 7).
    case checkRemoteToken(RemoteTokenDigest)
    // The first message of each session osmates-remoted opens for an agent's session (ADR-0150 point 8).
    case openRemoteAgentSession(RemoteAgentHello)
    // From osmates-remoted; a dialed socket rides as the attachment (ADR-0151).
    case reportRemoteNetwork(RemoteNetworkState)
    case askPairing(PairingAsk)
    case pairingAskEnded(DeviceFingerprint)
    case forgetPairedMac(DeviceFingerprint)
    case rememberRemoteMac(RemoteMac)
    case remoteDialed(RemoteDialID, RemoteDialOutcome)
    case deviceConnection(RemoteDeviceID, route: DeviceProtocol.Route, address: String, opened: Bool)
    // What came of the person's ask of the device key, which the helper's state carried.
    case deviceKeyDone(DeviceKeyRequest, DeviceKeyOutcome)
    // A paired Mac's or a passkey's request as the person within limits: the library, the questions and their answers,
    // a machine's view and Sign In; a paired Mac's control of an agent's session and of its machine's power too.
    case asDevice(RemoteDeviceID, DaemonRequest)
    // A device's view of a running machine: the worker's end of its socket rides as the reply's attachment (ADR-0174).
    case openRemoteView(machine: String)
    // For the question a paired Mac's Undo Agent Session asks first.
    case sessionUndo(machine: String)
    // For the app's marks alone (ADR-0174).
    case remoteViewers(after: UInt64?, wait: Duration)
    // The Tailnet listener's: what it serves, a passkey it checked, a sign-in's counter and the browsers that get Web
    // Push (ADR-0174).
    case reportTailnet(TailnetState)
    case registerPasskey(PasskeyRegistration)
    case passkeySignedIn(RemoteDeviceID, signCount: UInt32)
    case addPushSubscription(RemoteDeviceID, PushSubscription)
    case removePushSubscription(RemoteDeviceID, endpoint: String)
    // Cloud Clients' authorization server as the helper serves it, and what it serves (ADR-0194).
    case reportCloud(CloudState)
    case recordFunnel(FunnelRecord?)
    case registerCloudClient(CloudRegistration)
    case cloudClient(String)
    // Answered with the code once the person allows the client on this Mac.
    case requestCloudConsent(CloudConsentRequest)
    case cloudToken(CloudTokenRequest)
    case checkCloudToken(RemoteTokenDigest)

    // Remote for the person: settings, tokens and the sessions of remote clients (ADR-0150).
    case remoteStatus
    // Only the switches the client turns, applied to the settings osmatesd has.
    case changeRemoteSettings(RemoteSettingsChange)
    case remoteTokens
    case createRemoteToken(RemoteTokenRequest)
    // By id or name.
    case revokeRemoteToken(String)
    case remoteConnections
    // Paired Macs, the pairing window, and a dialed socket as the reply's attachment (ADR-0151).
    case remoteDevices
    case unpairDevice(String)
    case openPairingWindow
    case pairingStatus(after: UInt64?, wait: Duration)
    case typePairingCode(String)
    case closePairingWindow
    case connectRemoteMac(RemoteMacRequest)
    // This Mac's device key: read once with the keychain's dialog, or a new one that every paired Mac pairs with again.
    case allowDeviceKey
    case renewDeviceKey
    // A link that adds a passkey at this Mac's tailnet name, once within 10 minutes.
    case invitePasskey
    // Cloud clients the person allowed, and revoking one (ADR-0194).
    case cloudGrants
    case revokeCloudGrant(CloudGrantID)
    // The answers a new cloud client waits for, which only the app gives.
    case cloudConsents(after: UInt64?, wait: Duration)
    case answerCloudConsent(CloudConsentID, allow: Bool)

    // The person's credentials, for the app and the command line only; a value goes in with an add or a change and no
    // reply carries one (ADR-0160).
    case credentials
    case addCredential(CredentialRequest, value: Data)
    case changeCredential(name: String, CredentialChange, value: Data?)
    case removeCredential(name: String)
    case grantCredential(CredentialGrantRequest)
    case revokeCredential(name: String, from: CredentialRevocation)
    case trustCredentialAuthority(machine: String, remove: Bool)

    // What this Mac may run, as osmatesd decides it (ADR-0164 point 3).
    case edition
    // What the organization set through its MDM, as osmatesd reads it (ADR-0195).
    case managedPolicy

    // osmatesd alone holds the account's tokens; the app runs the browser step and hands back the redirect address.
    case account
    case beginBrowserSignIn
    case finishBrowserSignIn(flow: AccountFlowID, callback: URL)
    // A code for the account's page on any device, which osmatesd polls for until the sign-in ends.
    case beginDeviceCode
    // Only watches the sign-in osmatesd polls for, so a wait cut short ends nothing.
    case deviceCodeOutcome(flow: AccountFlowID, wait: Duration)
    case cancelSignIn(flow: AccountFlowID)
    case signOutAccount(removeThisMac: Bool)
    case accountMacs
    case removeAccountMac(AccountMacID)
    case refreshAccount
    // An activation file the account's page made for this Mac's machine ID.
    case importAccountFile(Data)
    // The report to the team the organization names, and where this install stands with it (ADR-0239).
    case teamReport

    // The person's GitHub Actions runner pools, for the app and the command line only (ADR-0184).
    case ciRunners
    case addCIRunner(CIRunnerPool)
    case removeCIRunner(name: String)

    // The organization's image repositories, or the person's, and their images with the person's logins (ADR-0197).
    case imageRepositories
    case setImageRepositories([RegistryReference])
    case organizationImages(credentials: [String: RegistryCredential])

    // A client sends it again when its session was cut before the reply (ADR-0093 point 15).
    public var isReadOnly: Bool {
        switch self {
        case .status, .listVirtualMachines, .info, .screenshot, .displayState, .waitForDisplay, .listTemplates,
            .latestRestoreImage, .library, .thumbnail, .offeredChecksum, .storageEstimate, .listSnapshots,
            .snapshotScreen, .resourceLimits, .log, .events, .job, .jobOutput, .listJobs, .machineAccess, .approvals,
            .waitForApproval, .permissions, .bringBackStatus, .auditRecords, .auditMachines, .verifyAudit,
            .auditExportSchedule, .recordings, .recordingIndex, .daemonLog, .notices, .handleNotice, .remoteHello,
            .remoteHelperState, .checkRemoteToken,
            .remoteStatus, .remoteTokens, .remoteConnections, .remoteDevices, .pairingStatus, .credentials, .edition,
            .managedPolicy, .sessionUndo, .remoteViewers, .ciRunners, .cloudClient, .checkCloudToken, .cloudGrants,
            .cloudConsents, .imageRepositories, .organizationImages, .account, .deviceCodeOutcome, .accountMacs,
            .teamReport:
            true
        default:
            false
        }
    }

    // Checked for every request before anything else.
    public var allowedCallers: Set<DaemonCaller> {
        switch self {
        case .checkIn, .rejoin, .report, .reportProgress, .reportStep, .reportSetUp, .record, .guestAsks,
            .credentialRoutes, .admitCredentialFlow, .remoteViewEnded, .launcherApps, .launcherIcon, .openLauncher:
            [.worker]
        // Only through the helper, as the device it names (ADR-0174).
        case .openRemoteView, .sessionUndo:
            [.device]
        // Agents don't learn who views a machine; the approval of a cloud client is the person's on this Mac.
        case .notices, .handleNotice, .remoteViewers, .cloudConsents, .answerCloudConsent:
            [.app]
        // A paired Mac answers the person's questions too, through the helper (ADR-0151 point 7).
        case .approvals, .answerApproval:
            [.app, .device]
        case .startAtLogin:
            [.login]
        case .remoteHello, .remoteHelperState, .endRemoteSession, .checkRemoteToken, .openRemoteAgentSession,
            .reportRemoteNetwork, .askPairing, .pairingAskEnded, .forgetPairedMac, .rememberRemoteMac, .remoteDialed,
            .deviceConnection, .deviceKeyDone, .asDevice, .reportTailnet, .registerPasskey, .passkeySignedIn,
            .addPushSubscription, .removePushSubscription, .reportCloud, .recordFunnel, .registerCloudClient,
            .cloudClient, .requestCloudConsent, .cloudToken, .checkCloudToken:
            [.remote]
        case .remoteStatus, .changeRemoteSettings, .remoteTokens, .createRemoteToken, .revokeRemoteToken,
            .remoteConnections, .remoteDevices, .unpairDevice, .openPairingWindow, .pairingStatus, .typePairingCode,
            .closePairingWindow, .connectRemoteMac, .allowDeviceKey, .renewDeviceKey, .invitePasskey, .cloudGrants,
            .revokeCloudGrant:
            [.app, .person]
        // Never an agent's session, a paired Mac or a worker (ADR-0160).
        case .credentials, .addCredential, .changeCredential, .removeCredential, .grantCredential, .revokeCredential,
            .trustCredentialAuthority:
            [.app, .person]
        case .permissions, .grant, .revoke, .setClientProfile, .sshEndpoint, .openGuestStream, .editSnapshot,
            .bringBackStatus,
            .auditRecords, .auditMachines, .verifyAudit, .recordings, .recordingIndex, .daemonLog, .setMachineBackups,
            .makeTemplate, .removeTemplate, .auditExportSchedule, .changeAuditExportSchedule:
            [.app, .person]
        case .snapshotCodeSession:
            [.person]
        case .openAgentSession:
            [.person]
        case .start, .pause, .resume, .remountShares, .setPassword, .restartMachine, .isolate:
            [.app, .person, .worker]
        // A paired Mac's window's; osmatesd serves a passkey none of them (ADR-0151 point 1, ADR-0174).
        case .personControl, .undoAgentSession:
            [.app, .person, .worker, .device]
        // An agent narrows a machine's network access; its gate refuses every other setting (ADR-0086 decision 13).
        case .changeSetting:
            [.app, .person, .worker, .agent]
        // An agent's session within its profile and grants, which its gate checks (ADR-0191).
        case .usbDevices, .attachUSB, .detachUSB:
            [.app, .person, .worker, .agent]
        // Only the library, its menu bar extra and the machine's window ask for it for the person (ADR-0074 point 8,
        // ADR-0111).
        case .showWindow:
            [.app, .worker]
        case .machineAccess, .acquireControl, .releaseControl, .waitForApproval:
            [.agent]
        case .library:
            [.app, .person, .worker, .agent, .device]
        // A paired device signs a machine in from the password this Mac keeps (ADR-0034, ADR-0174).
        case .signIn:
            [.app, .person, .worker, .agent, .device]
        // And a paired Mac's, within what osmatesd serves a device (ADR-0151 point 1).
        case .stop, .suspendMachine, .startMachine:
            [.app, .person, .worker, .agent, .device]
        case .status, .listVirtualMachines, .info, .screenshot, .displayState, .waitForDisplay,
            .perform, .resizeDisplay, .setSeamless, .guest, .waitForGuestAgent, .listTemplates, .latestRestoreImage,
            .thumbnail, .inspectInstallationFile, .inspectDiskImage, .offeredChecksum, .storageEstimate,
            .cloneMachine,
            .deleteMachine, .createSnapshot, .listSnapshots, .revertSnapshot, .deleteSnapshot, .snapshotScreen,
            .resourceLimits, .log, .events, .changeForwards, .startJob, .job, .jobOutput, .cancelJob, .listJobs,
            .surveyImport:
            [.app, .person, .worker, .agent]
        case .writePreparationDisc:
            [.app, .person]
        // An agent's session reads it too, for what the MCP server tells agents (ADR-0164 point 3).
        case .edition:
            [.app, .person, .agent]
        // An agent's session reads it too, for the keys the MCP server names (ADR-0195).
        case .managedPolicy:
            [.app, .person, .agent]
        // A pool's credential goes to GitHub, so no agent's session, paired Mac or worker reaches them (ADR-0184).
        case .ciRunners, .addCIRunner, .removeCIRunner:
            [.app, .person]
        // A login goes to the registry; an agent's session lists the library's templates instead (ADR-0197).
        case .imageRepositories, .setImageRepositories, .organizationImages:
            [.app, .person]
        // Only the app shows the account's page and takes its answer.
        case .beginBrowserSignIn, .finishBrowserSignIn:
            [.app]
        // The person's account: an agent's session reads the edition alone, and no paired Mac or worker reaches it.
        case .account, .beginDeviceCode, .deviceCodeOutcome, .cancelSignIn, .signOutAccount, .accountMacs,
            .removeAccountMac, .refreshAccount, .importAccountFile, .teamReport:
            [.app, .person]
        }
    }
}

public enum DaemonReply: Codable, Equatable, Sendable {
    case status(ServiceStatus)
    case virtualMachine(VirtualMachineStatus)
    case virtualMachines([VirtualMachineStatus])
    case info(MachineInfo)
    // Where the diff of a stopping machine's workspace goes, when its stop takes one (ADR-0082).
    case stopped(workspaceDiff: String?)
    case shareMount(ShareMount)
    case isolation(IsolationReport)
    case usbDevices(USBDeviceListing)
    case usbDeviceChange(USBDeviceChange)
    case screenshot(Screenshot)
    case displayState(DisplayState)
    case displayWait(DisplayWait)
    case displayResize(DisplayResizeResult)
    case seamless(SeamlessState)
    // The icons osmatesd has no pixels for, and the apps that have a launcher (ADR-0249 point 12).
    case launcherIconsWanted(LauncherIconsWanted)
    case guest(GuestReply)
    case guestAgentWait(GuestAgentWait)
    case verification(Verification)
    case sshEndpoint(SSHEndpoint)
    case forwards([ForwardStatus])
    // The stream's socket travels as the reply's attachment.
    case guestStream
    case templates([MachineTemplate])
    case restoreImage(RestoreImage)
    case library(LibraryListing)
    case thumbnail(MachineThumbnail?)
    case installationFile(InstallationFileInfo)
    case diskImage(DiskImageInfo)
    case importSurvey(ImportSurvey)
    case offeredChecksum(URL?)
    case estimate(StorageEstimate)
    case machine(MachineDetails)
    case snapshot(SnapshotRecord)
    case snapshots([SnapshotDetails])
    case reverted(RevertResult)
    case screen(Data?)
    case resourceLimits(ResourceLimits)
    case log(String)
    case events([VirtualMachineEvent])
    case job(JobStatus)
    case jobs([JobStatus])
    case output(GuestOutputChunk)
    // Carries the shared network's system object as an attachment when sharedNetwork is set.
    case assignment(MachineAssignment)
    case lease(MachineLease?)
    case access([MachineAccess])
    case approvals([ApprovalRequest])
    case approvalOutcome(ApprovalOutcome)
    case permissions(AgentPermissions)
    case grant(PermissionGrant)
    case count(Int)
    // Nil once osmatesd answered through the worker's `answerGuest` (ADR-0131).
    case guestAnswer(GuestHostAnswer?)
    case bringBack([BringBack])
    case auditPage(AuditPage)
    case auditMachines([AuditedMachine])
    case auditVerification(AuditVerification)
    case auditExportSchedule(AuditExportScheduleStatus)
    case recordings([RecordingSummary])
    case recordingIndex(RecordingIndexPage)
    case notices(NoticePage)
    case remoteHelper(RemoteHelperState)
    case remoteAgentSession(RemoteAgentSession)
    case remoteStatus(RemoteStatus)
    case remoteTokens([RemoteToken])
    case remoteTokenCreated(RemoteTokenCreated)
    case remoteConnections([RemoteConnection])
    case remoteDevices(RemoteDevices)
    case pairingStatus(PairingStatus)
    case pairingTyped(PairingTyped)
    case pairingAnswer(PairingAnswer)
    case remoteMac(RemoteMac)
    case deviceReference(DeviceReference)
    // The socket travels as the reply's attachment.
    case remoteMacConnection(RemoteMacConnection)
    case deviceKeyRenewed(DeviceKeyRenewal)
    case passkeyInvite(PasskeyInvite)
    // The view's socket travels as the reply's attachment.
    case remoteView(RemoteViewOpened)
    case sessionUndo(RemoteSessionUndo?)
    case remoteViewers(RemoteViewers)
    case cloudGrants([CloudGrant])
    case cloudConsents(CloudConsents)
    case cloudRegistered(CloudRegistered)
    case cloudClient(CloudClientRecord?)
    // The authorization code, which only the helper's request gets back (ADR-0194).
    case cloudCode(String)
    case cloudToken(CloudTokenOutcome)
    case cloudAccess(CloudAccess)
    case credentials([CredentialSummary])
    case credential(CredentialSummary)
    case credentialTrust(GuestTrustState)
    case credentialRoutes(CredentialRoutes?)
    case edition(Entitlement)
    case managedPolicy(ManagedPolicy)
    case account(AccountStatus)
    case accountBrowserSignIn(AccountBrowserSignIn)
    case accountDeviceCode(AccountDeviceCode)
    case accountDeviceCodeOutcome(AccountDeviceCodeOutcome)
    case accountMacs([AccountMac])
    case teamReport(TeamMacReportView)
    case imageRepositories(ImageRepositoryList)
    case organizationImages(OrganizationImageListing)
    case ciRunners([CIRunnerPoolStatus])
    case ciRunner(CIRunnerPoolStatus)
    case done
    case failure(ServiceError)
    case rejected(String)
}

// Sent on the session the worker opened.
public enum WorkerRequest: Codable, Equatable, Sendable {
    case screenshot(maxPixelSize: Int?, display: Int)
    case displayState(display: Int)
    case waitForDisplay(DisplayCondition, timeout: Duration, display: Int)
    // osmatesd names the caller: the client's session, or itself (ADR-0074).
    case perform([InputAction], by: InputCaller, origin: InputOrigin, frame: FrameID?)
    case callerEnded(InputCaller)
    case showWindow
    // An agent's lease, which the window shows (ADR-0077 point 12).
    case beginControl(ControlState)
    case showControl(ControlState?)
    case resizeDisplay(DisplaySpec, display: Int)
    case snapshot(into: URL, includingMemory: Bool)
    case guest(GuestRequest)
    case waitForAgent(Duration)
    case agentStatus
    case workerLog
    case apply(MachineSettingChange)
    // The machine's policy as its run's path takes it, over the worker's revision, and the run's state (ADR-0086).
    case applyEgress(EgressPolicy, over: Int)
    case settleEgress
    case egressStatus
    case clipboardStatus
    case soundStatus
    case cameraStatus
    // A recording's video, into the file osmatesd names (ADR-0101 point 13).
    case startVideo(into: URL, session: AgentSessionID, limits: VideoLimits)
    case stopVideo(session: AgentSessionID)
    case shares
    case discDrives
    case usbDevices
    case attachUSB(USBDeviceSelector)
    case detachUSB(USBDeviceSelector)
    case activity
    case memory
    case displays
    case remountShares
    case pause
    case resume
    // A forced stop, and a creation's end, turn the machine off at once (ADR-0060, ADR-0063).
    case powerOff
    // osmatesd's stop asks the guest to shut down; a suspend saves the machine and turns it off (ADR-0064).
    case stop
    case suspend
    // Whether the machine can suspend now, for an update's plan (ADR-0093 point 6).
    case suspendRefusal
    case forwards
    case openGuestStream(port: UInt16)
    // A device's view, under the id osmatesd gave it; the reply carries its socket (ADR-0174).
    case openView(UUID, viewer: String)
    // osmatesd's answer to a program's request, for the agent to hand on (ADR-0131).
    case answerGuest(GuestHostCallID, GuestHostAnswer)
    // A join with a lease carries the new network's serialisation as its attachment (ADR-0078, amended 2026-12-08).
    case leaveSharedNetwork
    case joinSharedNetwork(SharedNetworkJoin)
    // Where the filter hands the TLS flows of the machine's grants, and the credential proxy's records (ADR-0160).
    case setCredentialRoutes(CredentialRoutes?)
    case noteEgress([EgressRecord])
    case setTrust(GuestTrustRequest)
    // A firmware update's steps in Windows, which osmatesd alone sends and no client's request carries (ADR-0172).
    case bitLocker(BitLockerRequest)
    case waitForWindowsBoot(timeout: Duration)
    // A Windows machine's apps in Mac windows of their own; the endpoint's reply carries it as its attachment (ADR-0249
    // points 2 and 13).
    case setSeamless(on: Bool, opening: String?)
    case seamlessState
    case seamlessEndpoint(app: String?, opened: Bool)
}

public enum WorkerReply: Codable, Equatable, Sendable {
    case screenshot(Screenshot)
    case displayState(DisplayState)
    case displayWait(DisplayWait)
    case displayResize(DisplayResizeResult)
    case guest(GuestReply)
    case guestAgentWait(GuestAgentWait)
    case agentStatus(GuestAgentStatus)
    case clipboardStatus(ClipboardStatus)
    case soundStatus(SoundStatus?)
    case cameraStatus(CameraStatus?)
    case egressApplied(EgressApplied)
    case egressSettled(AppliedEgress)
    case egressStatus(EgressStatus)
    case video(VideoSummary?)
    case shares([ShareStatus])
    case discDrives([DiscDrive])
    case usbDevices(USBDeviceListing)
    case usbDeviceChange(USBDeviceChange)
    case activity(MachineActivity?)
    case memory(MachineMemory?)
    case displays(MachineDisplays?)
    case shareMount(ShareMount)
    case log(String)
    case snapshot(SnapshotTaken)
    case suspended(Suspension)
    case suspendRefusal(SuspendRefusal?)
    case controlBegan(pausedByPerson: Bool)
    case forwards([ForwardStatus])
    case delivered(Bool)
    case trust(GuestTrustState)
    case bitLocker(BitLockerAnswer)
    case windowsBoot(WindowsBootWait)
    // The stream's socket travels as the reply's attachment (ADR-0084).
    case guestStream
    // The view's socket travels as the reply's attachment (ADR-0174).
    case view
    case seamless(SeamlessState)
    // The worker's XPC endpoint travels as the reply's attachment (ADR-0249 point 13).
    case endpoint
    case done
    case failure(ServiceError)
    case rejected(String)
}

// What a client hands with a request beside the descriptors, which travel in `files`' order: the entries of the folder
// it walked, the file the person chose, and the folder's path (ADR-0117).
public struct HandedSourceShape: Codable, Hashable, Sendable {
    public var folder: String?
    public var chosen: String?
    public var entries: [String]
    public var files: [String]

    public init(folder: String?, chosen: String?, entries: [String], files: [String]) {
        self.folder = folder
        self.chosen = chosen
        self.entries = entries
        self.files = files
    }

    public init(_ source: HandedSource) {
        self.init(
            folder: source.folder, chosen: source.chosen, entries: source.entries, files: source.files.map(\.name))
    }
}

import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

// Which requests the trail records, for whom, and what of their outcome (ADR-0098 points 2 and 3).
@Suite struct DaemonRequestAuditTests {
    enum Expected: Equatable {
        // Recorded whoever asks.
        case change
        // Recorded for an agent's session only.
        case read
        case none
    }

    static let id = VirtualMachineID()
    static let job = JobID()
    static let spec = VirtualMachineSpec(
        name: "spec", cpuCount: 1, memorySize: 512 << 20,
        boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
    static let process = GuestProcessRequest(["/bin/echo", "x"])
    static let runnerPool = CIRunnerPool(
        name: "linux-ci", source: "debian-ci", slots: 2,
        github: GitHubRunnerScope(owner: "octo-org", repository: "app"), credential: "github-runners")

    // One of each request, and of each guest request.
    static let samples: [DaemonRequest] = [
        .status, .start(spec), .stop(id, force: false, workspace: .take, discardingMemory: false),
        .suspendMachine(named: "dev"), .pause(id), .resume(id), .listVirtualMachines,
        .info(machine: "dev", includingSpace: false),
        .changeSetting(.clipboard(.off), machine: "dev"), .remountShares(machine: "dev"),
        .isolate(machine: "dev", network: .blocked), .usbDevices(machine: "dev"),
        .attachUSB(USBDeviceSelector(vendorID: 0x0781, productID: 0x5581), machine: "dev"),
        .detachUSB(USBDeviceSelector(vendorID: 0x0781, productID: 0x5581, serial: "4C530001"), machine: "dev"),
        .screenshot(id, display: 0),
        .displayState(id, display: 1),
        .waitForDisplay(
            id, display: 0, until: .changed(since: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1)),
            timeout: .seconds(1)),
        .perform([.type("x")], machine: id, frame: nil), .showWindow(machine: id),
        .resizeDisplay(machine: "dev", display: 0, width: 800, height: 600, scale: nil),
        .setSeamless(machine: "dev", on: true),
        .waitForGuestAgent(id, wait: .seconds(1)), .signIn(machine: "dev", assumingLocked: false),
        .setPassword("pw-7f3a", machine: "dev"), .sshEndpoint(machine: "dev", user: nil, renewHostKey: false),
        .openGuestStream(machine: "dev", port: 22), .changeForwards(machine: "dev", add: [], remove: []),
        .listTemplates, .latestRestoreImage, .library(includingSpace: false), .thumbnail(id),
        .inspectInstallationFile(template: "windows-11", name: "x.iso"), .inspectDiskImage(name: "x.img"),
        .offeredChecksum(URL(filePath: "/x")),
        .storageEstimate(template: "debian-13", diskSize: 1, file: nil, imageURL: nil, image: nil, volume: nil),
        .cloneMachine(CloneRequest(source: "dev", name: "copy")), .makeTemplate(machine: "dev"),
        .removeTemplate(machine: "dev"),
        .startMachine(named: "dev", options: StartOptions()), .restartMachine(named: "dev"),
        .deleteMachine(named: "dev"),
        .createSnapshot(machine: "dev", name: nil, includingMemory: false),
        .snapshotCodeSession(machine: "dev", agent: .claude),
        .listSnapshots(machine: "dev", includingReclaimableBytes: false),
        .revertSnapshot(machine: "dev", snapshot: "s"), .deleteSnapshot(machine: "dev", snapshot: "s"),
        .editSnapshot(machine: "dev", snapshot: "s", SnapshotEdit(isKept: true)),
        .snapshotScreen(machine: "dev", snapshot: "s"), .resourceLimits(machine: "dev"),
        .log(.console, machine: "dev", limit: 10), .events(after: nil, machine: "dev", wait: .zero),
        .startJob(.deleteMachine("dev"), source: nil),
        .surveyImport(HandedSourceShape(folder: "/m", chosen: nil, entries: ["a.vmx"], files: ["a.vmx"])),
        .writePreparationDisc, .job(job, wait: .zero),
        .jobOutput(job, stream: .standardOutput, offset: 0, length: 1, wait: .zero), .cancelJob(job), .listJobs,
        .checkIn(id, worker: 7),
        .rejoin(MachineAssignment(spec: spec), state: .running, worker: 7),
        .report(WorkerReport(.running, worker: 7), machine: id), .reportProgress(0.5, machine: id),
        .reportStep(.installingGuestAgent, worker: 7, machine: id), .record(.personTookControl, machine: id),
        // GuestHostRequests records a guest's own calls by `guest` (ADR-0131).
        .guestAsks(
            GuestHostCall(
                id: GuestHostCallID(String(repeating: "a", count: 32))!, action: .restart,
                caller: GuestCaller(account: "root", accountID: "0", processID: 1, image: "sh", isAdministrator: true)),
            worker: 7, machine: id),
        .credentialRoutes(gateway: IPAddress("192.168.64.1")!, worker: 7, machine: id),
        .admitCredentialFlow(sourcePort: 51_000, host: CredentialHost(name: "api.github.com"), worker: 7, machine: id),
        .reportSetUp(MacOSLocale.NotSet(), worker: 7, machine: id),
        .launcherApps(
            machine: id, apps: [GuestApp(id: "a", name: "A", icon: String(repeating: "a", count: 64))], digest: "d"),
        .launcherIcon(machine: id, icon: String(repeating: "a", count: 64), pixels: Data(count: 4)),
        .openLauncher(machine: id, app: "a"),
        .openAgentSession(AgentSessionHello(processIdentifier: 500, kind: .mcp(profile: .full, reportedName: nil))),
        .machineAccess,
        .acquireControl(machine: "dev", minutes: nil, wait: .zero), .releaseControl(machine: "dev"),
        .personControl(.pause, machine: "dev"), .undoAgentSession(machine: "dev", expecting: UUID()),
        .approvals(after: nil, wait: .zero), .answerApproval(ApprovalID(), .deny),
        .waitForApproval(ApprovalID(), wait: .zero), .permissions,
        .grant(GrantRequest(client: "c", target: .newMachines, scopes: [.observe], duration: .day)),
        .revoke(RevokeRequest(client: "c")), .setClientProfile(ClientProfileRequest(client: "c", profile: .operator)),
        .bringBackStatus, .auditRecords(AuditQuery()), .auditMachines,
        .verifyAudit, .recordings(machine: nil), .recordingIndex(RecordingIndexQuery(id: RecordingID())),
        .daemonLog(since: Date(timeIntervalSince1970: 0), limit: 1024),
        .notices(after: nil, wait: .zero, delivering: true), .handleNotice(.room, sequence: 1),
        .setMachineBackups(included: true), .startAtLogin,
        .remoteHello(RemoteHelperHello(fingerprint: nil)), .remoteHelperState(after: nil, wait: .zero),
        .endRemoteSession(RemoteSessionID()), .checkRemoteToken(RemoteTokenDigest(of: "osm_x")),
        .openRemoteAgentSession(
            RemoteAgentHello(credential: .token(RemoteTokenDigest(of: "osm_x")), era: .modern, address: "")),
        .remoteStatus, .changeRemoteSettings(RemoteSettingsChange(local: true)), .remoteTokens,
        .createRemoteToken(RemoteTokenRequest(name: "ci")), .revokeRemoteToken("ci"), .remoteConnections,
        .reportRemoteNetwork(.listening),
        .askPairing(PairingAsk(name: "Laptop", fingerprint: fingerprint, code: "042917")),
        .pairingAskEnded(fingerprint), .forgetPairedMac(fingerprint),
        .rememberRemoteMac(
            RemoteMac(name: "Studio", fingerprint: fingerprint, address: "studio.local", pairedAt: .now)),
        .remoteDialed(RemoteDialID(), .connected(session: nil)),
        .deviceConnection(RemoteDeviceID(), route: .events, address: "192.168.1.20:52160", opened: true),
        .asDevice(RemoteDeviceID(), .library(includingSpace: false)), .remoteDevices, .unpairDevice("Laptop"),
        .openPairingWindow, .pairingStatus(after: nil, wait: .zero), .typePairingCode("042917"), .closePairingWindow,
        .connectRemoteMac(RemoteMacRequest(mac: "Studio", route: .events)),
        .deviceKeyDone(DeviceKeyRequest(number: 1, action: .allow), .refused(.denied)), .allowDeviceKey,
        .renewDeviceKey, .credentials,
        .addCredential(CredentialRequest(name: "gh", uses: [use], variable: "GH_TOKEN"), value: Data(secret.utf8)),
        .changeCredential(name: "gh", CredentialChange(uses: [use], value: true), value: Data(secret.utf8)),
        .removeCredential(name: "gh"), .grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev")),
        .revokeCredential(name: "gh", from: .machine("dev")),
        .trustCredentialAuthority(machine: "dev", remove: true), .edition, .managedPolicy,
        .ciRunners, .addCIRunner(runnerPool), .removeCIRunner(name: "linux-ci"),
        .auditExportSchedule, .changeAuditExportSchedule(AuditExportChange(folder: "/Users/me/Audit", keep: 7)),
        .imageRepositories, .setImageRepositories([RegistryReference(registry: "ghcr.io", repository: "acme/base")]),
        .organizationImages(credentials: ["ghcr.io": RegistryCredential(username: "me", secret: secret)]),
        .reportTailnet(.serving(site)), .invitePasskey,
        .registerPasskey(
            PasskeyRegistration(
                code: "AAAAAAAAAAAAAAAAAAAAAA", name: "iPhone", site: site, credential: Data([1]),
                publicKey: Data("key".utf8), signCount: 0)),
        .passkeySignedIn(.passkey(), signCount: 1), .addPushSubscription(.passkey(), subscription),
        .removePushSubscription(.passkey(), endpoint: "https://web.push.apple.com/a"),
        .openRemoteView(machine: "dev"), .remoteViewEnded(UUID(), .closed, worker: 7, machine: id),
        .sessionUndo(machine: "dev"), .remoteViewers(after: nil, wait: .zero),
        .reportCloud(.serving(site)), .recordFunnel(FunnelRecord(name: site)),
        .registerCloudClient(
            CloudRegistration(name: "Claude", redirectURIs: ["https://claude.ai/cb"], authMethod: .none)),
        .cloudClient("osmc-0123456789abcdef0123456789abcdef"), .requestCloudConsent(cloudConsent),
        .cloudToken(
            CloudTokenRequest(clientID: "c", secret: "oss_x", grant: .refresh(token: "osr_secret", scope: nil))),
        .checkCloudToken(RemoteTokenDigest(of: "osa_x")), .cloudGrants, .revokeCloudGrant(cloudGrant),
        .cloudConsents(after: nil, wait: .zero), .answerCloudConsent(CloudConsentID(), allow: true),
        .account, .beginBrowserSignIn, .finishBrowserSignIn(flow: flow, callback: callback), .beginDeviceCode,
        .deviceCodeOutcome(flow: flow, wait: .seconds(25)), .cancelSignIn(flow: flow),
        .signOutAccount(removeThisMac: true), .accountMacs, .removeAccountMac(mac), .refreshAccount,
        .importAccountFile(activationFile), .teamReport,
    ]

    static let flow = AccountFlowID()
    static let authorizationCode = "c0d3-7f3a9e"
    static let callback = URL(
        string: "com.osmates:/oauth/callback?code=\(authorizationCode)&state=s1&iss=https://account.tablepro.app")!
    static let mac = AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh")!
    static let activationFile = Data("eyJhbGciOiJFZDI1NTE5In0.e30.c2ln".utf8)

    static let cloudGrant = CloudGrantID()
    static let cloudConsent = CloudConsentRequest(
        client: CloudClientFacts(
            clientID: "osmc-0123456789abcdef0123456789abcdef", name: "Claude", redirectHost: "claude.ai",
            documentHost: nil, localhostOnly: false),
        redirectURI: "https://claude.ai/cb", challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
        resource: "https://studio.tail1234.ts.net:8443/mcp", scope: "mcp", profile: .operator, passkey: .passkey())

    static let site = TailnetName("studio.tail1234.ts.net")!
    static let subscription = PushSubscription(
        endpoint: "https://web.push.apple.com/a", p256dh: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
        auth: Data(count: 16), addedAt: .now)!

    static let secret = "ghp_3c9f1e77ab02d4"
    static let use = CredentialUse(
        host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer "))

    static let fingerprint = DeviceFingerprint(spki: Data("laptop".utf8))

    static let guests: [GuestRequest] = [
        .startProcess(process, id: "ab", again: false),
        .writeInput(process: "ab", data: Data(), offset: 0, closing: true, wait: .zero),
        .readOutput(process: "ab", stream: .standardOutput, offset: 0, length: 1, wait: .zero),
        .waitForProcess(process: "ab", wait: .zero), .signalProcess(process: "ab", signal: .terminate),
        .releaseProcess(process: "ab"), .readFile(path: "/x", offset: 0, length: 1),
        .writeFile(GuestFileWrite(path: "/x", offset: 0, data: Data(), truncates: true)), .fileStatus(path: "/x"),
        .fileDigest(path: "/x"), .info, .sessionState, .loginFocus(wait: .seconds(3)), .clipboardState,
        .readClipboard(part: .text, sequence: 1, offset: 0, length: 1),
        .stageClipboard(stage: 1, offset: 0, total: 1, data: Data("c".utf8)), .setClipboard(ClipboardSet()),
        .accessibilityTree(.tree(AccessibilityTreeRequest(), mode: .full)),
        .accessibilityTree(.changes(since: "3f9a0c21", timeout: .seconds(5))),
        .elementAction(ElementAction(ref: "e1", kind: .invoke)),
    ]

    // Exhaustive, so a new request decides here, and is given a sample above.
    static func expected(_ request: DaemonRequest) -> Expected {
        switch request {
        case .start, .stop, .suspendMachine, .pause, .resume, .changeSetting, .remountShares, .isolate, .attachUSB,
            .detachUSB, .perform, .resizeDisplay, .setSeamless, .signIn, .setPassword, .sshEndpoint, .openGuestStream,
            .changeForwards,
            .cloneMachine,
            .makeTemplate, .removeTemplate,
            .startMachine, .restartMachine, .deleteMachine, .createSnapshot, .snapshotCodeSession, .revertSnapshot,
            .deleteSnapshot,
            .editSnapshot, .startJob, .cancelJob, .acquireControl, .releaseControl, .personControl, .undoAgentSession,
            .answerApproval, .grant, .revoke, .setClientProfile, .setMachineBackups, .startAtLogin,
            .changeRemoteSettings, .createRemoteToken, .revokeRemoteToken, .unpairDevice, .openPairingWindow,
            .typePairingCode, .closePairingWindow, .connectRemoteMac, .rememberRemoteMac, .forgetPairedMac,
            .allowDeviceKey, .renewDeviceKey, .addCredential, .changeCredential, .removeCredential, .grantCredential,
            .revokeCredential, .trustCredentialAuthority, .invitePasskey, .registerPasskey, .addPushSubscription,
            .removePushSubscription, .openRemoteView, .addCIRunner, .removeCIRunner, .requestCloudConsent,
            .answerCloudConsent, .revokeCloudGrant, .changeAuditExportSchedule, .setImageRepositories,
            .finishBrowserSignIn, .beginDeviceCode, .signOutAccount, .removeAccountMac, .importAccountFile:
            .change
        case .info, .screenshot, .thumbnail, .listSnapshots, .snapshotScreen, .resourceLimits, .log, .usbDevices:
            .read
        case .guest(let guest, _):
            switch guest {
            case .startProcess, .signalProcess, .writeFile, .stageClipboard, .setClipboard, .elementAction: .change
            case .readFile, .fileStatus, .fileDigest, .info, .sessionState, .loginFocus, .clipboardState,
                .readClipboard, .accessibilityTree:
                .read
            case .writeInput, .readOutput, .waitForProcess, .releaseProcess: .none
            }
        case .status, .listVirtualMachines, .displayState, .waitForDisplay, .showWindow, .waitForGuestAgent,
            .listTemplates, .latestRestoreImage, .library, .inspectInstallationFile, .inspectDiskImage, .surveyImport,
            .writePreparationDisc,
            .offeredChecksum, .storageEstimate, .events, .job, .jobOutput, .listJobs, .checkIn, .rejoin, .report,
            .reportProgress, .reportStep, .reportSetUp, .record, .guestAsks, .credentialRoutes, .admitCredentialFlow,
            .launcherApps, .launcherIcon, .openLauncher, .openAgentSession, .machineAccess, .approvals,
            .waitForApproval, .permissions, .bringBackStatus, .auditRecords, .auditMachines, .verifyAudit, .recordings,
            .recordingIndex, .daemonLog, .notices, .handleNotice, .remoteHello, .remoteHelperState,
            .endRemoteSession, .checkRemoteToken, .openRemoteAgentSession, .remoteStatus, .remoteTokens,
            .remoteConnections, .remoteDevices, .pairingStatus, .reportRemoteNetwork, .askPairing, .pairingAskEnded,
            .remoteDialed, .deviceConnection, .deviceKeyDone, .asDevice, .credentials, .edition, .managedPolicy,
            .reportTailnet,
            .passkeySignedIn, .remoteViewEnded, .sessionUndo, .remoteViewers, .ciRunners, .auditExportSchedule,
            .reportCloud,
            .recordFunnel, .registerCloudClient, .cloudClient, .cloudToken, .checkCloudToken, .cloudGrants,
            .cloudConsents, .imageRepositories, .organizationImages, .account, .beginBrowserSignIn,
            .deviceCodeOutcome, .cancelSignIn, .accountMacs, .refreshAccount, .teamReport:
            .none
        }
    }

    static var everything: [DaemonRequest] {
        samples + guests.map { DaemonRequest.guest($0, machine: id) }
    }

    @Test func coversEveryRequest() {
        let names = Set(Self.samples.map { Mirror(reflecting: $0).children.first?.label ?? "\($0)" })
        #expect(names.count == Self.samples.count && Self.samples.count == 174, "every request but guest, once")
        #expect(Set(Self.guests.map(AuditDetail.guestOp)).count == 19)
    }

    @Test func recordsChangesForEveryoneAndReadsForAgentsOnly() {
        for request in Self.everything {
            for caller in DaemonCaller.allCases {
                let call = request.auditCall(by: caller)
                switch Self.expected(request) {
                case .change: #expect(call != nil, "\(request) by \(caller)")
                case .read: #expect((call != nil) == (caller == .agent), "\(request) by \(caller)")
                case .none: #expect(call == nil, "\(request) by \(caller)")
                }
            }
        }
    }

    // A cloud client's request to the Mac names the client as the person reads it, never its challenge, and the answer
    // and a revocation are the person's; no code, token or secret reaches the trail (ADR-0194).
    @Test func recordsCloudClientsWithoutTheirSecrets() throws {
        let asked = try #require(DaemonRequest.requestCloudConsent(Self.cloudConsent).auditCall(by: .remote))
        #expect(
            asked.detail["client"] == AuditValue("Claude") && asked.detail["redirectHost"] == AuditValue("claude.ai"))
        #expect(asked.detail["profile"] == AuditValue("operator") && asked.detail["challenge"] == nil)
        let answer = try #require(DaemonRequest.answerCloudConsent(CloudConsentID(), allow: false).auditCall(by: .app))
        #expect(answer.detail["allow"] == AuditValue(false))
        let revoke = try #require(DaemonRequest.revokeCloudGrant(Self.cloudGrant).auditCall(by: .person))
        #expect(revoke.detail["grant"] == AuditValue(Self.cloudGrant.rawValue))
        let token = DaemonRequest.cloudToken(
            CloudTokenRequest(clientID: "c", secret: "oss_x", grant: .refresh(token: "osr_secret", scope: nil)))
        #expect(token.auditCall(by: .remote) == nil && !token.keepsErrorText)
        #expect(DaemonReply.cloudCode("osc_x").auditOutcome(keepingText: true).1.isEmpty)
    }

    // Never the browser's answer, its code, an activation file or the account's address.
    @Test func recordsTheAccountByItsIDAlone() throws {
        let signIn = try #require(
            DaemonRequest.finishBrowserSignIn(flow: Self.flow, callback: Self.callback).auditCall(by: .app))
        #expect(signIn.op == "finishBrowserSignIn" && signIn.machine == nil && signIn.detail.isEmpty)
        #expect(!signIn.keepsErrorText && !"\(signIn)".contains(Self.authorizationCode))
        let imported = try #require(DaemonRequest.importAccountFile(Self.activationFile).auditCall(by: .person))
        #expect(imported.op == "importAccountFile" && imported.detail.isEmpty && !imported.keepsErrorText)
        #expect(try #require(DaemonRequest.beginDeviceCode.auditCall(by: .person)).detail.isEmpty)
        let signOut = DaemonRequest.signOutAccount(removeThisMac: false)
        #expect(signOut.auditCall(by: .person)?.detail == ["removeThisMac": false])
        #expect(
            DaemonRequest.removeAccountMac(Self.mac).auditCall(by: .app)?.detail == [
                "mac": "dev_01jbvh7pn9e3sv4bzq4rqk4kzh"
            ])
        for request in [
            DaemonRequest.account, .accountMacs, .refreshAccount, .beginBrowserSignIn, .cancelSignIn(flow: Self.flow),
            .deviceCodeOutcome(flow: Self.flow, wait: .zero),
        ] {
            #expect(request.auditCall(by: .person) == nil && request.auditCall(by: .app) == nil, "\(request)")
        }

        let id = try #require(AccountID("acct_01jbvh7pn9e3sv4bzq4rqk4kzh"))
        let signedIn = AccountStatus(
            availability: .signedIn, accountID: id, email: "ada@example.com", teams: ["Acme"], macsInUse: 1,
            macLimit: 3, machineID: String(repeating: "ab", count: 32))
        #expect(DaemonReply.account(signedIn).auditOutcome(keepingText: true).1 == ["account": AuditValue(id.rawValue)])
        let signedOut = AccountStatus(availability: .signedOut, problem: .revokeFailed)
        #expect(DaemonReply.account(signedOut).auditOutcome(keepingText: true).1 == ["problem": "revokeFailed"])
        let codeSignedIn = DaemonReply.accountDeviceCodeOutcome(.signedIn(signedIn))
        #expect(codeSignedIn.auditOutcome(keepingText: true).1 == ["account": AuditValue(id.rawValue)])
        let wait = DaemonRequest.deviceCodeOutcome(flow: Self.flow, wait: .zero)
        #expect(wait.deviceCodeSignIn(answered: codeSignedIn) == Self.flow)
        for reply in [
            DaemonReply.accountDeviceCodeOutcome(.waiting), .accountDeviceCodeOutcome(.failed(.expired)),
            .accountDeviceCodeOutcome(.failed(.cancelled)), .account(signedIn),
        ] {
            #expect(wait.deviceCodeSignIn(answered: reply) == nil, "\(reply)")
        }
        #expect(DaemonRequest.beginDeviceCode.deviceCodeSignIn(answered: codeSignedIn) == nil)
        #expect(Self.samples.filter(\.actsOnTheAccount).map(\.caseName) == ["signOutAccount", "removeAccountMac"])
        let code = AccountDeviceCode(
            flow: Self.flow, userCode: "BCDF-GHJK",
            verificationURI: URL(string: "https://account.tablepro.app/device")!, expiresAt: .now)
        #expect(DaemonReply.accountDeviceCode(code).auditOutcome(keepingText: true).1.isEmpty)
    }

    // A runner pool's requests are the app's and the person's, and the trail names the pool, its source, GitHub's
    // repository and API host and the credential, never a token (ADR-0184).
    @Test func recordsRunnerPoolsByTheirNames() throws {
        let add = try #require(Self.samples.first { $0.caseName == "addCIRunner" })
        let call = try #require(add.auditCall(by: .person))
        #expect(call.op == "addCIRunner")
        #expect(call.machine == nil)
        #expect(call.detail["runner"] == AuditValue("linux-ci"))
        #expect(call.detail["github"] == AuditValue("octo-org/app"))
        #expect(call.detail["api"] == AuditValue("api.github.com"))
        #expect(call.detail["credential"] == AuditValue("github-runners"))
        for name in ["ciRunners", "addCIRunner", "removeCIRunner"] {
            let request = try #require(Self.samples.first { $0.caseName == name })
            #expect(request.allowedCallers == [.app, .person], "\(name)")
        }
        #expect(Self.samples.first { $0.caseName == "ciRunners" }?.isReadOnly == true)
    }

    // The daily export's change is the person's, recorded with its folder and count; reading it is not (ADR-0196).
    @Test func recordsAChangeOfTheDailyExport() throws {
        let change = try #require(Self.samples.first { $0.caseName == "changeAuditExportSchedule" })
        let call = try #require(change.auditCall(by: .person))
        #expect(call.machine == nil && call.detail == ["folder": AuditValue("/Users/me/Audit"), "keep": 7])
        let off = DaemonRequest.changeAuditExportSchedule(AuditExportChange(off: true))
        #expect(off.auditCall(by: .app)?.detail == ["off": true])
        for name in ["auditExportSchedule", "changeAuditExportSchedule"] {
            let request = try #require(Self.samples.first { $0.caseName == name })
            #expect(request.allowedCallers == [.app, .person], "\(name)")
        }
        let read = DaemonRequest.auditExportSchedule
        #expect(read.isReadOnly && read.auditCall(by: .app) == nil)
    }

    // The person's repositories are recorded by name; a listing, which carries the person's logins, is not, and no agent's
    // session reaches any of them (ADR-0197).
    @Test func recordsTheImageRepositoriesAndNeverALogin() throws {
        let change = try #require(Self.samples.first { $0.caseName == "setImageRepositories" })
        #expect(change.auditCall(by: .person)?.detail == ["repositories": .texts(["ghcr.io/acme/base"])])
        for name in ["imageRepositories", "setImageRepositories", "organizationImages"] {
            let request = try #require(Self.samples.first { $0.caseName == name })
            #expect(request.allowedCallers == [.app, .person], "\(name)")
        }
        let listing = try #require(Self.samples.first { $0.caseName == "organizationImages" })
        #expect(listing.isReadOnly && listing.auditCall(by: .person) == nil && listing.auditCall(by: .app) == nil)
    }

    // A credential's requests name it, its hosts and its machine, and never carry its value into the trail or a
    // failure's text; only the app and the command line make them (ADR-0160).
    @Test func recordsCredentialsWithoutTheirValues() throws {
        let requests = Self.samples.filter { request in
            [
                "credentials", "addCredential", "changeCredential", "removeCredential", "grantCredential",
                "revokeCredential", "trustCredentialAuthority",
            ].contains(request.caseName)
        }
        #expect(requests.count == 7)
        for request in requests {
            #expect(request.allowedCallers == [.app, .person], "\(request.caseName)")
            let call = request.auditCall(by: .person)
            #expect(!"\(String(describing: call))".contains(Self.secret), "\(request.caseName)")
        }
        let add = try #require(Self.samples.first { $0.caseName == "addCredential" }?.auditCall(by: .person))
        #expect(add.detail["credential"] == "gh" && add.detail["variable"] == "GH_TOKEN" && !add.keepsErrorText)
        #expect(add.detail["uses"] == .texts([Self.use.description]))
        let grant = try #require(Self.samples.first { $0.caseName == "grantCredential" }?.auditCall(by: .app))
        #expect(grant.machine == AuditMachine(name: "dev") && grant.detail["withClones"] == false)
        let revoke = try #require(
            DaemonRequest.revokeCredential(name: "gh", from: .all).auditCall(by: .app))
        #expect(revoke.machine == nil && revoke.detail == ["credential": "gh", "all": true])
        let trust = try #require(
            Self.samples.first { $0.caseName == "trustCredentialAuthority" }?.auditCall(by: .person))
        #expect(trust.machine == AuditMachine(name: "dev") && trust.detail == ["remove": true])
    }

    // The app follows notices with nothing in the trail and nothing in a recording (ADR-0110 point 2).
    @Test func recordsNoNoticeRequest() {
        for request: DaemonRequest in [
            .notices(after: 3, wait: .seconds(25), delivering: false), .handleNotice(.room, sequence: 1),
        ] {
            for caller in DaemonCaller.allCases {
                #expect(request.auditCall(by: caller) == nil, "\(request) by \(caller)")
            }
            #expect(!request.changesScreen, "\(request)")
        }
    }

    // ADR-0077 point 10, ADR-0150 point 6.
    @Test func recordsTheConfirmedSnapshotAndOnlyTheSwitchesTurned() throws {
        let snapshot = UUID()
        let undo = try #require(DaemonRequest.undoAgentSession(machine: "dev", expecting: snapshot).auditCall(by: .app))
        #expect(undo.op == "undoAgentSession" && undo.machine == AuditMachine(name: "dev"))
        #expect(undo.detail == ["snapshot": AuditValue(snapshot.uuidString)])
        let local = try #require(
            DaemonRequest.changeRemoteSettings(RemoteSettingsChange(local: false)).auditCall(by: .person))
        #expect(local.op == "changeRemoteSettings" && local.detail == ["local": false])
        let both = try #require(
            DaemonRequest.changeRemoteSettings(RemoteSettingsChange(local: true, network: false)).auditCall(by: .app))
        #expect(both.detail == ["local": true, "network": false])
    }

    // The Agents window's Save takes the place of the client's grants on the target (ADR-0107 point 4).
    @Test func recordsAReplacingGrant() throws {
        let request = GrantRequest(
            client: "c", target: .machine("dev"), scopes: [.observe], duration: .day, replacing: true)
        let call = try #require(DaemonRequest.grant(request).auditCall(by: .person))
        #expect(call.detail["replace"] == true)
        var adding = request
        adding.replacing = false
        #expect(try #require(DaemonRequest.grant(adding).auditCall(by: .person)).detail["replace"] == nil)
    }

    @Test func namesAJobByItsKindAndTheMachine() throws {
        let call = try #require(
            DaemonRequest.startJob(.execute(machine: "dev", process: Self.process, input: nil), source: nil)
                .auditCall(by: .person))
        #expect(call.op == "exec" && call.startsJob && !call.keepsErrorText)
        #expect(call.machine == AuditMachine(name: "dev"))
        #expect(call.detail["program"] == "/bin/echo" && call.detail["argc"] == 2)
        #expect(
            DaemonRequest.screenshot(Self.id, display: 0).auditCall(by: .agent)?.machine == AuditMachine(id: Self.id))
        #expect(DaemonRequest.listVirtualMachines.auditSummary.op == "listVirtualMachines")

        // A throwaway run names its source, which `audit show <source>` finds it by.
        let run = try #require(
            DaemonRequest.startJob(.run(RunRequest(source: "dev", process: Self.process)), source: nil)
                .auditCall(by: .agent))
        #expect(run.op == "run" && run.startsJob && run.machine == AuditMachine(name: "dev"))
        let network = try #require(
            DaemonRequest.changeSetting(.network(.shared(name: "lab")), machine: "dev").auditCall(by: .person))
        #expect(network.op == "changeSetting" && network.detail == ["network": "shared:lab"])
        let hostOnly = try #require(
            DaemonRequest.changeSetting(.network(.hostOnly(name: "lab")), machine: "dev").auditCall(by: .person))
        #expect(hostOnly.detail == ["network": "host-only:lab"])
        #expect(DaemonRequest.verifyAudit.caseName == "verifyAudit" && DaemonRequest.status.caseName == "status")
    }

    // A start sent directly records what a start sent as a job does, but its readiness (ADR-0114).
    @Test func recordsAStartsBasicDisplayAndDriversEitherWay() throws {
        let options = StartOptions(opensWindow: false, basicDisplay: true, installsDrivers: true)
        let direct = try #require(DaemonRequest.startMachine(named: "dev", options: options).auditCall(by: .person))
        #expect(
            direct.detail == [
                "window": false, "network": true, "basicDisplay": true, "installsDrivers": true,
            ])
        let job = try #require(
            DaemonRequest.startJob(.startMachine(name: "dev", readiness: .running, options: options), source: nil)
                .auditCall(by: .person))
        #expect(job.detail == direct.detail.merging(["readiness": "running"]) { _, new in new })
        let plain = try #require(DaemonRequest.startMachine(named: "dev", options: StartOptions()).auditCall(by: .app))
        #expect(plain.detail == ["window": true, "network": true])
    }

    // A read's mode or the read it compares with, and the read's id, which the host makes (ADR-0142).
    @Test func aTreeRequestRecordsModeSinceAndTheReadsID() throws {
        let read = DaemonRequest.guest(
            .accessibilityTree(.tree(AccessibilityTreeRequest(scope: .screen), mode: .skeleton)), machine: Self.id)
        #expect(try #require(read.auditCall(by: .agent)).detail == ["scope": "screen", "mode": "skeleton"])
        let changes = DaemonRequest.guest(
            .accessibilityTree(.changes(since: "3f9a0c21", timeout: .seconds(5))), machine: Self.id)
        #expect(try #require(changes.auditCall(by: .agent)).detail == ["since": "3f9a0c21"])
        #expect(read.auditCall(by: .person) == nil, "a read is recorded for an agent's session only")

        let tree = AccessibilityTree(displayWidth: 1, displayHeight: 1, scope: .focused, elements: [], walked: 0)
        let reply = DaemonReply.guest(.accessibilityTree(AccessibilityRead(id: "0a1b2c3d", mode: .full, tree: tree)))
        #expect(reply.auditOutcome(keepingText: false).1 == ["read": "0a1b2c3d"])
    }

    // A read of the login screen keeps its wait and what had the keyboard, for an agent's session (ADR-0145).
    @Test func aLoginFocusReadRecordsItsWaitAndTheFocus() throws {
        let read = DaemonRequest.guest(.loginFocus(wait: .seconds(3)), machine: Self.id)
        let call = try #require(read.auditCall(by: .agent))
        #expect(call.detail == ["waitMs": 3000] && call.keepsErrorText)
        #expect(read.auditCall(by: .person) == nil)
        let reply = DaemonReply.guest(.loginFocus(.otherControl))
        #expect(reply.auditOutcome(keepingText: true).1 == ["focus": "otherControl"])
    }

    // A perform that names a frame keeps it, as the screenshot it came from keeps its own (ADR-0108).
    @Test func recordsTheFrameAnInputNames() throws {
        let frame = try #require(FrameID("5e0c9b21-1287"))
        let click = InputAction.click(at: DisplayPoint(x: 1, y: 2), button: .left, count: 1, modifiers: [])
        let named = try #require(DaemonRequest.perform([click], machine: Self.id, frame: frame).auditCall(by: .agent))
        #expect(named.op == "perform" && named.detail["frame"] == "5e0c9b21-1287")
        let unnamed = try #require(DaemonRequest.perform([click], machine: Self.id, frame: nil).auditCall(by: .agent))
        #expect(unnamed.detail["frame"] == nil)
    }

    @Test func keepsNoErrorTextOfRequestsThatCarrySecrets() {
        let secret: [DaemonRequest] = [
            .startJob(.execute(machine: "dev", process: Self.process, input: nil), source: nil),
            .startJob(.run(RunRequest(source: "dev", process: Self.process)), source: nil),
            .startJob(
                .createMachine(
                    MachineRequest(name: "x", image: "debian-13", cpuCount: 1, memorySize: 1, diskSize: 1)),
                source: nil),
            .startJob(.resumeCreation("x"), source: nil),
            .startJob(.clipboard(ClipboardFileTransfer(machine: "dev", direction: .toGuest, paths: [])), source: nil),
            .perform([.type("x")], machine: Self.id, frame: nil), .setPassword("x", machine: "dev"),
            .signIn(machine: "dev", assumingLocked: false),
            .addCredential(CredentialRequest(name: "gh", uses: [Self.use]), value: Data(Self.secret.utf8)),
            .changeCredential(name: "gh", CredentialChange(value: true), value: Data(Self.secret.utf8)),
            // A link's code, which the trail never carries.
            .registerPasskey(
                PasskeyRegistration(
                    code: "AAAAAAAAAAAAAAAAAAAAAA", name: "iPhone", site: Self.site, credential: Data([1]),
                    publicKey: Data("key".utf8), signCount: 0)),
            // A cloud client's code, refresh token or secret.
            .cloudToken(
                CloudTokenRequest(clientID: "c", secret: "oss_x", grant: .refresh(token: "osr_secret", scope: nil))),
            // The account's authorization code, and an activation file.
            .finishBrowserSignIn(flow: Self.flow, callback: Self.callback), .importAccountFile(Self.activationFile),
        ]
        let secretGuests: [GuestRequest] = [
            .startProcess(Self.process, id: "ab", again: false),
            .writeInput(process: "ab", data: Data(), offset: 0, closing: true, wait: .zero),
            .writeFile(GuestFileWrite(path: "/x", offset: 0, data: Data(), truncates: true)),
            .stageClipboard(stage: 1, offset: 0, total: 1, data: Data("c".utf8)), .setClipboard(ClipboardSet()),
            .readClipboard(part: .text, sequence: 1, offset: 0, length: 1),
            .elementAction(ElementAction(ref: "e1", kind: .invoke)),
        ]
        let keeping = Self.everything.filter(\.keepsErrorText).count
        #expect(secret.allSatisfy { !$0.keepsErrorText })
        #expect(secretGuests.allSatisfy { !DaemonRequest.guest($0, machine: Self.id).keepsErrorText })
        #expect(keeping == Self.everything.count - 9 - secretGuests.count, "only these drop their text")
        #expect(DaemonRequest.setPassword("pw-7f3a", machine: "dev").auditCall(by: .app)?.detail.isEmpty == true)
    }

    @Test func outcomesNameTheErrorRefusalOrQuestion() {
        let typed = DaemonReply.failure(.invalidInput("“typed-55” cannot be typed on a US keyboard."))
        let (failed, _) = typed.auditOutcome(keepingText: false)
        #expect(failed == AuditOutcome(.failed, error: "invalidInput"))
        #expect(typed.auditOutcome(keepingText: true).0.text?.contains("typed-55") == true)

        let refused = DaemonReply.failure(
            .notPermitted(PermissionDenial(operation: "Deleting dev", reason: .profile(.readOnly))))
        #expect(
            refused.auditOutcome(keepingText: false).0
                == AuditOutcome(.refused, error: "notPermitted", operation: "Deleting dev", reason: "profile read-only")
        )

        let question = ApprovalID()
        let asked = DaemonReply.failure(
            .approvalPending(ApprovalTicket(id: question, summary: "use dev", expiresAt: .now)))
        #expect(asked.auditOutcome(keepingText: false).0.question == question.description)
        #expect(asked.auditOutcome(keepingText: false).0.result == .asked)
        #expect(DaemonReply.done.auditOutcome(keepingText: false).0 == .ok)
    }

    @Test func onlyTheAppAndThePersonReadTheTrail() {
        for request in [DaemonRequest.auditRecords(AuditQuery()), .auditMachines, .verifyAudit] {
            #expect(request.allowedCallers == [.app, .person])
            #expect(request.isReadOnly)
        }
    }

    // The person's backup setting is a change the trail records, with what it was set to (ADR-0124 point 7).
    @Test func recordsAChangeOfBackups() throws {
        let request = DaemonRequest.setMachineBackups(included: true)
        #expect(request.allowedCallers == [.app, .person])
        #expect(!request.isReadOnly)
        let call = try #require(request.auditCall(by: .person))
        #expect(call.op == "setMachineBackups" && call.machine == nil)
        #expect(call.detail == ["included": AuditValue(true)])
    }

    // osmatesd's own log for diagnostics: a read the trail does not record, for no caller (ADR-0100 point 17).
    @Test func recordsNoReadOfOsmatesdsOwnLog() {
        let request = DaemonRequest.daemonLog(since: .now, limit: 1 << 20)
        for caller in DaemonCaller.allCases {
            #expect(request.auditCall(by: caller) == nil, "\(caller)")
        }
    }

    // ADR-0152: a disc's change by the disc's name, never its folder.
    @Test func describesADiscChangeByName() throws {
        let insert = try #require(
            DaemonRequest.changeSetting(
                .disc(.insert(URL(filePath: "/Users/me/Downloads/osmdisc1.iso"), drive: 1, force: false)),
                machine: "dev"
            ).auditCall(by: .person))
        #expect(insert.op == "changeSetting")
        #expect(insert.detail == ["disc": .object(["drive": 1, "force": false, "insert": "osmdisc1.iso"])])
        let eject = try #require(
            DaemonRequest.changeSetting(.disc(.eject(drive: 1, force: true)), machine: "dev").auditCall(by: .person))
        #expect(eject.detail == ["disc": .object(["drive": 1, "force": true, "eject": true])])
    }
}

// osmatesd: the per-user LaunchAgent; launchd starts it on the first message to any of its Mach services.

import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesContracts
import OSMatesCredentialProxy
import OSMatesDomain
import OSMatesEdition
import OSMatesImages
import OSMatesLaunchers
import OSMatesPlatform
import OSMatesStorage
import OSMatesVmnet
import OSMatesXPC
import Virtualization
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "daemon")

// A lookup of the newest restore image, in a process of its own (ADR-0068).
if CommandLine.arguments.dropFirst() == [RestoreImages.argument] {
    Task { exit(await RestoreImages.answerLatest()) }
    dispatchMain()
}

// One disk image unpacked from standard input, in a process of its own (ADR-0090).
if CommandLine.arguments.dropFirst().first == ImageUnpacker.argument {
    exit(ImageUnpacker.answer(Array(CommandLine.arguments.dropFirst(2))))
}

// One Windows ISO read from standard input, in a process of its own (ADR-0115).
if CommandLine.arguments.dropFirst() == [WindowsMediaReader.argument] {
    exit(WindowsMediaReader.answer())
}

// Another app's machine, from the descriptors from 3 on and its manifest on standard input (ADR-0117).
if CommandLine.arguments.dropFirst().first == MachineImportReader.argument {
    exit(MachineImportReader.answer(Array(CommandLine.arguments.dropFirst(2))))
}

// The daemon runs from OSMates.app/Contents/Helpers, next to the worker app.
guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
    logger.fault("osmatesd cannot locate its own executable")
    exit(EXIT_FAILURE)
}
// The OSMates.app osmatesd runs from asks the person (ADR-0077) and holds its build; one replaced before osmatesd read
// it starts nothing and answers restarting (ADR-0093 points 1 and 5).
let application = AppSignature.launchPath(executable: executable)
let installed = AppSignature(launchPath: application)

// The login job, which launchd runs each time it loads it: once per login session it asks osmatesd to start the
// machines set to start at login, and only when one is or the install's team approved its report (ADR-0123 point 5).
if CommandLine.arguments.dropFirst() == [LoginJob.argument] {
    let loginLogger = Logger(subsystem: "com.osmates.OSMates", category: "login")
    guard installed.own != .replaced else {
        loginLogger.notice("osmatesd's bundle was replaced; the login job starts nothing")
        exit(EXIT_SUCCESS)
    }
    Task {
        let store = FileMachineStore(sshConfiguration: SSHConfigEditor.defaultIncludedFile)
        let connection = DaemonConnection.login(build: installed.own.signature)
        let outcome = await LoginJob.run(
            sessions: SystemLoginSessions(), machines: { try await store.machines() },
            teamApproved: { (try? FileTeamMacReportStore().state())?.isApproved ?? false },
            ask: { try await connection.startAtLogin() })
        // launchctl names the program inside the app only; the path says which build launchd ran.
        loginLogger.notice(
            "\(outcome.description, privacy: .public) (\(executable.path(percentEncoded: false), privacy: .public))")
        exit(outcome.exitCode)
    }
    dispatchMain()
}

let gate = UpdateGate(check: { await installed.isReplaced() })
if installed.own == .replaced {
    logger.notice("osmatesd's bundle was replaced before it started; it answers restarting")
}
let workerApplication = executable.deletingLastPathComponent().appending(path: "OSMatesWorker.app")
// A build without the agents or Windows' drivers still makes machines; they just lack them (ADR-0016, ADR-0028,
// ADR-0030, ADR-0042, ADR-0043). GuestAgents.json names the agents (ADR-0040).
let resources = executable.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
var guestAgents: [GuestOperatingSystem: URL] = [:]
do {
    for entry in try GuestAgentPackages.manifest(in: resources).agents {
        let file = GuestAgentPackages.file(of: entry, in: resources)
        guard FileManager.default.fileExists(atPath: file.path) else {
            logger.error("The guest agent \(file.path, privacy: .public) is missing")
            continue
        }
        guestAgents[entry.system] = file
    }
} catch {
    logger.error("The guest agents are missing: \(String(describing: error), privacy: .public)")
}
let windowsDrivers = resources.appending(path: "WindowsDrivers", directoryHint: .isDirectory)
for driver in WindowsDriver.all.map(\.folder) + [
    WindowsInstaller.winFsp.folder, WindowsGraphicsDriver.current.file.folder,
] {
    let folder = windowsDrivers.appending(path: driver)
    if !FileManager.default.fileExists(atPath: folder.path) {
        logger.error("The Windows driver \(folder.path, privacy: .public) is missing")
    }
}

// Debug defaults simulate an older macOS: TestMacOSVersion lowers what osmatesd reads, never raising it past the Mac's
// own, so that suites run the paths of the previous macOS on a Mac on the current one (ADR-0221).
#if DEBUG
    let testMacOSVersion = UserDefaults.standard.string(forKey: "TestMacOSVersion").flatMap { MacOSVersion($0) }
#else
    let testMacOSVersion: MacOSVersion? = nil
#endif
let macOS = SystemHostFacts.macOS.lowered(to: testMacOSVersion)
if macOS != SystemHostFacts.macOS {
    logger.notice("osmatesd takes this Mac for \(macOS.description, privacy: .public), as a test asks")
}
// Virtualization.framework says what it allows and whether it runs here; the engine has the Mac's processors and
// memory (ADR-0047, ADR-0106). Each framework says whether its machines may run their own hypervisor (ADR-0205), and
// Metal how the GPU aligns a Windows guest's surfaces, which the engine's 3D needs (ADR-0193); macOS what it offers
// (ADR-0221).
let allowed = VZVirtualMachineConfiguration.self
let host = HostCapacity(
    processorCount: ProcessInfo.processInfo.processorCount, memorySize: ProcessInfo.processInfo.physicalMemory,
    virtualization: EngineLimits(
        cpuCounts: allowed.minimumAllowedCPUCount...allowed.maximumAllowedCPUCount,
        memorySizes: allowed.minimumAllowedMemorySize...allowed.maximumAllowedMemorySize,
        nestedVirtualization: VZGenericPlatformConfiguration.isNestedVirtualizationSupported),
    engineNestedVirtualization: HypervisorNestedVirtualization().isSupported,
    engineLinearTextureAlignments: MetalLinearTextures().alignments,
    virtualizationIsSupported: VZVirtualMachine.isSupported, macOS: macOS)
// The audit trail beside the library, which osmatesd alone writes and which outlives every machine (ADR-0098).
let version = Bundle.main.releaseVersion
let auditStore = FileAuditStore()
let auditHeads = SystemLogAuditHeads(imagePathSuffix: "/" + UpdateBootstrap.bundleProgram)
// The machines of each closed file stay in the cache folder, so a start reads only the files without them.
let trail = AuditTrail(
    store: auditStore, heads: auditHeads,
    identity: AuditTrail.Identity(
        build: installed.own.signature, version: version, processIdentifier: getpid(), account: NSUserName()),
    saved: FileAuditIndexStore())
let reader = AuditReader(
    store: auditStore, heads: auditHeads, snapshot: { await trail.snapshot() }, machines: trail.machines)
// Agents' sessions on the machines the person chose, beside the trail, which anchors each recording (ADR-0101).
let recordingStore = FileRecordingStore()
let recordingReader = RecordingReader(store: recordingStore)
let hostNetwork = SystemHostNetwork()
// Debug only: TestUplinkInterface stands in for a VPN's tunnel, so shared networks move on real guests (ADR-0078).
#if DEBUG
    let uplink: @Sendable () -> NetworkUplink = {
        UserDefaults.standard.string(forKey: "TestUplinkInterface").map { .tunnel(interface: $0) }
            ?? hostNetwork.uplink()
    }
#else
    let uplink: @Sendable () -> NetworkUplink = { hostNetwork.uplink() }
#endif
let networks = VmnetNetworkProvider(uplink: uplink)
// ssh runs the CLI beside osmatesd as its ProxyCommand, with OSMates' file, which avoids the names the person's own
// configuration and this Mac use (ADR-0056).
let sshConfiguration = SSHConfigEditor.defaultIncludedFile
// Debug defaults simulate a disk space shortfall without filling a disk (ADR-0104).
#if DEBUG
    let roomToRun: @Sendable () -> UInt64 = {
        let bytes = UserDefaults.standard.integer(forKey: "TestRoomToRun")
        return bytes > 0 ? UInt64(bytes) : HostRoom.toRun
    }
    // The room warning reads it at each check, without filling a disk; the worker's pause still reads statfs (ADR-0110).
    let libraryFree: @Sendable () -> UInt64? = {
        let bytes = UserDefaults.standard.integer(forKey: "TestLibraryFree")
        return bytes > 0 ? UInt64(bytes) : nil
    }
    // A Mac without Rosetta for Linux, which macOS 27 always has (ADR-0134).
    let testRosetta: @Sendable () -> RosettaAvailability? = {
        UserDefaults.standard.string(forKey: "TestRosettaAvailability").flatMap(RosettaAvailability.init(rawValue:))
    }
#else
    let roomToRun: @Sendable () -> UInt64 = { HostRoom.toRun }
    let libraryFree: @Sendable () -> UInt64? = { nil }
    let testRosetta: @Sendable () -> RosettaAvailability? = { nil }
#endif
// Read at each start of a machine with Rosetta, as an install or a later macOS changes it (ADR-0134).
let rosettaAvailability: @Sendable () -> RosettaAvailability = {
    if let answer = testRosetta() { return answer }
    return switch VZLinuxRosettaDirectoryShare.availability {
    case .installed: .installed
    case .notInstalled: .notInstalled
    case .notSupported: .notSupported
    @unknown default: .notSupported
    }
}
// What an earlier osmatesd left is what was born before this one started; what this one stages is not (ADR-0124).
let startedAt = Date.now
let librarySettings = DefaultsLibrarySettings()
// A library on another volume that comes back takes the backup setting of now (ADR-0159).
let store = FileMachineStore(
    sshConfiguration: sshConfiguration, guestAgent: guestAgents[.linux], windowsGuestAgent: guestAgents[.windows],
    windowsDrivers: windowsDrivers, backsUpMachines: { [librarySettings] in librarySettings.backsUpMachines })
// A handed machine folder takes up to 1,024 descriptors, which its import child inherits (ADR-0117).
HandedFiles.raiseOpenFileLimit()
// Each machine's egress log, by its identifier, which outlives the machine until a purge (ADR-0086).
let egressFolder = URL.applicationSupportDirectory.appending(path: "OSMates/Egress", directoryHint: .isDirectory)
// The image cache's folder, which the person sets and which is found again on its own volume, else the default folder
// in Caches (ADR-0068).
let imageCacheLocation = ImageCacheLocation(
    defaultFolder: ImageCache.defaultDirectory, settings: librarySettings, volumes: SystemVolumes(),
    files: FileImageCacheFiles(), log: { logger.notice("\($0, privacy: .public)") })
let library = MachineLibrary(
    store: store,
    images: ImageCache(
        folder: { imageCacheLocation.folder() },
        unpacker: ImageUnpacker(executable: executable, allow: { try await gate.allowLaunch() })),
    restoreImages: RestoreImages(executable: executable),
    secrets: KeychainSecretStore(),
    hostNetwork: hostNetwork,
    bundleLock: FileBundleLock(),
    settings: librarySettings,
    hostLocale: SystemHostLocale(),
    importer: MachineImportReader(executable: executable, allow: { try await gate.allowLaunch() }),
    exporter: DiskExport(),
    hostXcode: SystemHostXcode(),
    host: host,
    defaultUser: GuestUserName.suggested(from: NSUserName()),
    sshCommand: executable.deletingLastPathComponent().appending(path: "osmates"),
    personSSH: SSHUserConfiguration(
        home: FileManager.default.homeDirectoryForCurrentUser, excluding: sshConfiguration),
    macName: LocalHostName.current(),
    hostBuild: SystemHostFacts.system.description,
    appBuild: installed.own.build,
    hostUserID: getuid(),
    gate: gate,
    protecting: [
        URL.applicationSupportDirectory.appending(path: "OSMates", directoryHint: .isDirectory),
        URL.cachesDirectory.appending(path: "OSMates", directoryHint: .isDirectory),
    ],
    roomToRun: roomToRun,
    log: { logger.notice("\($0, privacy: .public)") },
    egressFolder: egressFolder,
    discClones: URL.cachesDirectory.appending(path: "OSMates/Discs", directoryHint: .isDirectory),
    imageCache: imageCacheLocation
)
let processes = SystemProcessMonitor()
let hostFiles = HostFiles()
let presenter = WorkspaceAppPresenter(application: application)
// Agents reach it through OSMates' command-line tool alone, and their clients are found above it past macOS and the
// login shells (ADR-0077 point 2, ADR-0143).
let access = AgentAccess(
    store: FilePermissionStore(),
    identities: SystemCodeIdentity(processes: processes),
    processes: processes, presenter: presenter, files: hostFiles,
    library: library, commandLineIdentifier: UpdateBootstrap.commandLineIdentifier, loginShells: LoginShells.read)
// The person's credentials, one generic password each in the login keychain, and the proxy that puts a value in its
// placeholder's place for the machines it is granted to, with the authority's key in the login keychain (ADR-0160).
let credentialStore: any CredentialStore
let authorityKey: any AuthorityKeySource
let authorityFolder: URL
#if DEBUG
    if UserDefaults.standard.bool(forKey: TestCredentials.defaultKey) {
        credentialStore = TestCredentialStore()
        authorityKey = TestAuthorityKey()
        authorityFolder = TestCredentials.folder
    } else {
        credentialStore = KeychainCredentialStore()
        authorityKey = KeychainAuthorityKey()
        authorityFolder = URL.applicationSupportDirectory.appending(
            path: "OSMates/Credentials", directoryHint: .isDirectory)
    }
#else
    credentialStore = KeychainCredentialStore()
    authorityKey = KeychainAuthorityKey()
    authorityFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Credentials", directoryHint: .isDirectory)
#endif
let credentialLibrary = CredentialLibrary(store: credentialStore)
// The official account decides the edition where the build has one; without it, Free from 1.0.0 (ADR-0164).
let editionBuild = EditionBuild.installed(at: application, version: version)
let accountLogger = Logger(subsystem: "com.osmates.OSMates", category: "account")
// A Mac's report to its team, which MIT code builds from the library, the policy and the audit export's schedule once
// they exist below, and the account only carries (ADR-0239).
let teamReports = TeamMacReporter(store: FileTeamMacReportStore())
let accountContext = AccountContext(
    build: editionBuild, secrets: KeychainSecretStore(service: "com.osmates.OSMates.account", quiet: true),
    machine: SystemHostIdentity(),
    directory: URL.applicationSupportDirectory.appending(path: "OSMates/Account", directoryHint: .isDirectory),
    log: { accountLogger.notice("\($0, privacy: .public)") }, teamReports: teamReports)
let officialAccount: (any OfficialAccount)?
let account: any AccountService
#if DEBUG
    // No official account beside it, so a test account reaches neither the account service nor the keychain.
    if let test = TestAccount.named() {
        officialAccount = nil
        account = test
    } else {
        officialAccount = OfficialEdition.account(accountContext)
        account = officialAccount ?? UnavailableAccount()
    }
#else
    officialAccount = OfficialEdition.account(accountContext)
    account = officialAccount ?? UnavailableAccount()
#endif
let editionSource: any EditionSource
#if DEBUG
    if let test = TestEdition.named() {
        editionSource = test
    } else {
        editionSource = EditionSources.choose(for: editionBuild, official: officialAccount)
    }
#else
    editionSource = EditionSources.choose(for: editionBuild, official: officialAccount)
#endif
let editions = Editions(
    source: editionSource, build: editionBuild,
    log: { logger.error("\($0, privacy: .public)") })
Task {
    let entitlement = await editions.entitlement()
    logger.notice("osmatesd decides the edition: \(entitlement.description, privacy: .public)")
}
// What the organization set through its MDM: the managed preferences of the app's domain, read at each check and
// followed for running machines and Remote. A Debug osmatesd whose default TestManagedProfile names a profile's file
// reads that file instead, so tests need no installed profile (ADR-0195).
#if DEBUG
    let managedPreferences = ManagedPreferences(
        profile: UserDefaults.standard.string(forKey: "TestManagedProfile").map { URL(filePath: $0) })
#else
    let managedPreferences = ManagedPreferences()
#endif
let policy = OrganizationPolicy(source: managedPreferences)
let firstPolicy = managedPreferences.managedPolicy()
if !firstPolicy.isEmpty || !firstPolicy.problems.isEmpty {
    logger.notice(
        "osmatesd follows the organization's keys: \(firstPolicy.managedKeys.map(\.rawValue).joined(separator: ", "), privacy: .public)"
    )
}
for problem in firstPolicy.problems {
    logger.error("A managed key reads as its narrowest: \(problem.description, privacy: .public)")
}
let credentialBroker = CredentialBroker(
    proxy: NetworkCredentialProxy(authority: KeychainAuthority(folder: authorityFolder, key: authorityKey)),
    credentials: credentialLibrary)
// A release build with Sparkle's key reads the feed; a Debug osmatesd only the file TestUpdateFeed names (ADR-0240).
#if DEBUG
    let releaseFeed = UserDefaults.standard.string(forKey: "TestUpdateFeed").map { URL(filePath: $0) }
#else
    let appInfo = Bundle(url: application)
    let releaseFeed = (appInfo?.object(forInfoDictionaryKey: "SUPublicEDKey") as? String).flatMap { key in
        key.isEmpty ? nil : (appInfo?.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:))
    }
#endif
let releaseLogger = Logger(subsystem: "com.osmates.OSMates", category: "updates")
let releases = releaseFeed.map { feed in
    ReleaseCheck(
        source: AppReleaseCheckSource(app: application, feed: feed), editions: editions, running: version,
        macOS: macOS.version, log: { releaseLogger.notice("\($0, privacy: .public)") })
}
let supervisor = VirtualMachineSupervisor(
    networks: networks,
    launcher: WorkspaceWorkerLauncher(workerApplication: workerApplication),
    library: library,
    hostNetwork: hostNetwork,
    processes: processes,
    access: access,
    processIdentifier: getpid(),
    version: version,
    startedAt: startedAt,
    // The Mac's git reads a workspace's repository; the diffs no output names go beside the library (ADR-0082).
    workspaceTools: WorkspaceSync.Tools(
        git: SystemGit(), host: HostFiles(),
        diffs: URL.applicationSupportDirectory.appending(path: "OSMates/Workspaces", directoryHint: .isDirectory)),
    suspensions: FileSuspensionStore(),
    build: installed.own.build,
    gate: gate,
    audit: trail,
    systems: DefaultsHostSystemHistory(),
    rosettaAvailability: rosettaAvailability,
    credentials: credentialLibrary,
    editions: editions,
    policy: policy,
    networkRecords: FileNetworkRecordStore(),
    releases: releases
)
// A recording copies its machine's egress log lines from the folder the workers write them to (ADR-0101 point 17).
let recorder = SessionRecorder(
    store: recordingStore, source: supervisor, audit: trail, egress: (FileEgressLog(), egressFolder))
// Remote: settings, tokens and the agent sessions osmates-remoted opens with them (ADR-0150).
// A cloud client's approval opens the app, as an agent's question does (ADR-0194).
let remote = RemoteSessions(
    store: FileRemoteStore(), access: access, launcher: XPCRemoteHelperLauncher(),
    machineNetworks: { networks.ranges() }, sessionEnded: { await supervisor.agentSessionEnded($0) },
    presentConsent: { await presenter.openApp() }, managed: firstPolicy)
// A profile installed or removed later reaches Remote and the running machines at once (ADR-0195).
let policyLogger = Logger(subsystem: "com.osmates.OSMates", category: "policy")
Task {
    await policy.follow(from: firstPolicy) { changed in
        policyLogger.notice(
            "The organization's keys changed: \(changed.managedKeys.map(\.rawValue).joined(separator: ", "), privacy: .public)"
        )
        await remote.followManagedPolicy(changed)
        for failure in await supervisor.followManagedPolicy(changed) {
            policyLogger.error("\(failure, privacy: .public)")
        }
    }
}
// A network a machine is about to join is closed out on port 7331 before the machine gets its lease (ADR-0151 point 2).
networks.whenCreated { try await remote.machineNetworksChanged() }
// What the person is told: osmatesd decides, and only the app posts (ADR-0110).
let noticeLogger = Logger(subsystem: "com.osmates.OSMates", category: "notices")
let notices = Notices(
    source: SupervisorNoticeSource(supervisor: supervisor, library: library, freeOverride: libraryFree),
    presenter: presenter, toldUpdate: releases?.told,
    onChange: { notice in
        noticeLogger.notice(
            "\(notice.id.rawValue, privacy: .public) \(notice.isWithdrawn ? "withdrawn" : "due", privacy: .public)")
    })
// A library machine's watchdog restarts it when its guest agent stops answering, and the hour's restarts outlive
// osmatesd (ADR-0158).
let watchdogLogger = Logger(subsystem: "com.osmates.OSMates", category: "watchdog")
let watchdog = MachineWatchdog(
    target: SupervisorWatchdogTarget(supervisor: supervisor, library: library), audit: trail,
    store: FileWatchdogRestartStore(), log: { watchdogLogger.notice("\($0, privacy: .public)") })
// The files of writable shares that run on the Mac, noted at a start and compared at a stop or an agent session's end
// (ADR-0168).
let shareWatchLogger = Logger(subsystem: "com.osmates.OSMates", category: "share-watch")
let shareWatch = ShareWatch(
    target: SupervisorShareWatchTarget(supervisor: supervisor), files: HostShareFiles(), store: FileShareWatchStore(),
    log: { shareWatchLogger.error("\($0, privacy: .public)") })
// osmatesd exits only once its recordings and then the trail are closed: at SIGTERM, a restart for another build and
// an update's end.
let closeAndExit: @Sendable () -> Void = {
    Task {
        await recorder.closeAll(.osmatesdExit)
        await trail.close()
        exit(EXIT_SUCCESS)
    }
}
let termination = TerminationSignal(bound: .seconds(3)) {
    await recorder.closeAll(.osmatesdExit)
    await trail.close()
}
// A running macOS machine is saved while Software Update offers it an update, and Update macOS… saves it before it
// installs one (ADR-0133).
let macOSUpdateLogger = Logger(subsystem: "com.osmates.OSMates", category: "macos-updates")
#if DEBUG
    // A file's text as every macOS guest's `softwareupdate --list`, for guest checks on a guest offered nothing.
    let simulatedListing: @Sendable () -> Data? = {
        UserDefaults.standard.string(forKey: "TestSoftwareUpdateListing").flatMap {
            try? Data(contentsOf: URL(filePath: $0))
        }
    }
#else
    let simulatedListing: @Sendable () -> Data? = { nil }
#endif
let macOSUpdates = MacOSUpdates(
    supervisor: supervisor, library: library, gate: gate,
    log: { macOSUpdateLogger.notice("\($0, privacy: .public)") }, simulatedListing: simulatedListing)
// Templates through OCI registries, over URLSession with the Mac's proxies and trust (ADR-0186), and the organization's
// images with the person's repositories in osmatesd's defaults (ADR-0197).
let machineImages = MachineImages(
    supervisor: supervisor, files: FileMachineImageFiles(store: store),
    registries: OCIRegistries(userAgent: "OSMates/\(version)"), repositories: librarySettings)
let jobs = JobQueue(
    service: supervisor, output: FileJobOutputStore(), host: hostFiles, gate: gate, audit: trail, recording: recorder,
    macOSUpdates: macOSUpdates, images: machineImages)
gate.nameHolders(running: supervisor, jobs: jobs)
// The Mac's memory pressure and thermal state, which the notices and the schedule follow; a Debug osmatesd also takes a
// suite's feigned ones (ADR-0170).
let hostLogger = Logger(subsystem: "com.osmates.OSMates", category: "host")
#if DEBUG
    let feignedHost = TestHostConditions(memory: DispatchMemoryPressure(), thermal: ProcessInfoThermalState())
    let hostConditions = HostConditions(
        memory: feignedHost.memory, thermal: feignedHost.thermal, log: { hostLogger.notice("\($0, privacy: .public)") })
#else
    let hostConditions = HostConditions(
        memory: DispatchMemoryPressure(), thermal: ProcessInfoThermalState(),
        log: { hostLogger.notice("\($0, privacy: .public)") })
#endif
Task { await hostConditions.run() }
// The snapshots taken by schedule, which wait while the Mac is hot or short of memory (ADR-0079, ADR-0170).
let automaticSnapshots = AutomaticSnapshots(
    supervisor: supervisor, library: library, gate: gate, condition: { await hostConditions.current },
    log: { hostLogger.notice("\($0, privacy: .public)") })
// What programs in a guest ask for its machine, once the person allows it (ADR-0131).
let guestRequests = GuestHostRequests(
    supervisor: supervisor, library: library, gate: gate, access: access, audit: trail)
Task { await supervisor.answerGuests(with: guestRequests) }
let update = HostUpdate(
    supervisor: supervisor, library: library, jobs: jobs, gate: gate, app: installed, processIdentifier: getpid(),
    bringsBackAtStart: installed.own != .replaced, presenter: presenter, exit: closeAndExit)
// One that only answers restarting leaves the trail's lock to the next osmatesd, and its recordings to it.
if installed.own != .replaced {
    Task {
        await supervisor.record(with: recorder)
        await trail.open()
        await recorder.start()
    }
    Task {
        await supervisor.notify(with: notices)
        await notices.run()
    }
    if let releases {
        Task { await releases.run(telling: notices) }
    }
    Task {
        for await condition in await hostConditions.changes() {
            await notices.hostChanged(condition)
        }
    }
    Task {
        await supervisor.notify(with: watchdog)
        await watchdog.run()
    }
    Task {
        await supervisor.notify(with: macOSUpdates)
        await macOSUpdates.run()
    }
    Task {
        await supervisor.watchShares(with: shareWatch)
        await shareWatch.run()
    }
    Task { await supervisor.keepEgressLogs(FileEgressLog(), in: egressFolder) }
    Task { await supervisor.serveCredentials(with: credentialBroker) }
    Task {
        let networkLogger = Logger(subsystem: "com.osmates.OSMates", category: "networks")
        await supervisor.followUplink(reading: uplink) { networkLogger.notice("\($0, privacy: .public)") }
    }
}
// Downloads an earlier osmatesd left go on by themselves; an installation goes on once its worker rejoins. The backup
// setting and what an earlier osmatesd left to delete go first (ADR-0053, ADR-0124). Then the machines an update marked
// come back (ADR-0093).
let startup = Task {
    guard installed.own != .replaced else { return }
    // Before the machines come back, so that a remote session's lease waits for the next helper.
    await supervisor.keepRemoteSessions { id, clientKey in await remote.keep(id, clientKey: clientKey) }
    do {
        try await library.applyBackupSettingAtStart()
    } catch {
        logger.error("Some machine bundles stay in backups: \(String(describing: error), privacy: .public)")
    }
    await store.reclaim(leftBefore: startedAt)
    await supervisor.resume()
    await jobs.resumeCreations()
    await update.bringBack()
}
// GitHub Actions runner pools, each slot a throwaway run clone with a just-in-time runner; they fill again after the
// start above, once the runners an earlier osmatesd registered are gone from GitHub (ADR-0184).
let runnerLogger = Logger(subsystem: "com.osmates.OSMates", category: "ci-runners")
let ciRunners = CIRunnerPools(
    machines: SupervisorCIRunnerMachines(supervisor: supervisor, host: hostFiles),
    registry: URLSessionGitHubRunners(version: version), credentials: credentialLibrary, store: FileCIRunnerStore(),
    log: { runnerLogger.notice("\($0, privacy: .public)") })
if installed.own != .replaced {
    Task {
        await startup.value
        await ciRunners.start()
    }
}
// The daily export of the trail into the folder the person or the organization names, read beside the writer as
// `audit show` reads it; the trail's own folders take none (ADR-0196).
let exportLogger = Logger(subsystem: "com.osmates.OSMates", category: "audit-export")
let auditExports = AuditExportScheduler(
    exporter: AuditExporter(audit: reader, version: version), files: FileAuditExportFiles(),
    settings: librarySettings, policy: policy, home: NSHomeDirectory(), editions: editions, recorder: trail,
    forbidden: [FileAuditStore.defaultFolder.deletingLastPathComponent().path(percentEncoded: false)],
    log: { exportLogger.notice("\($0, privacy: .public)") })
if installed.own != .replaced {
    Task { await auditExports.start() }
}
let teamReportInputs = TeamMacReportInputs(
    build: editionBuild, edition: editions, policy: policy, host: SystemHostFacts(), auditExport: auditExports,
    secureEnclave: SecureEnclave.isAvailable, machines: { try await library.machines() },
    libraryFree: { try? await library.freeSpace().free })
Task { await teamReports.connect(teamReportInputs) }
// The machines set to start at login, after the start above, when the login job asks (ADR-0123 point 8).
let loginStarts = LoginStarts(
    supervisor: supervisor, library: library, host: host, gate: gate, afterStartup: { await startup.value })
Task { await automaticSnapshots.run() }
// Each Windows app of a machine gets a launcher in ~/Applications/OSMates, from the template beside osmatesd, which
// osmatesd signs ad hoc and knows by its code directory hash (ADR-0249 points 12 and 13).
let launcherLogger = Logger(subsystem: "com.osmates.OSMates", category: "launchers")
let launchers = Launchers(
    files: LauncherStore.installed(helpers: executable.deletingLastPathComponent(), application: application),
    machines: LibraryLauncherMachines(library: library), build: installed.own.signature,
    log: { launcherLogger.notice("\($0, privacy: .public)") })
Task { await supervisor.keepLaunchers(with: launchers) }
// A job definition registered before the launchers' service lacks it until it is registered again, as the login job's.
let launcherService: LauncherService?
do {
    launcherService = try LauncherService(
        launchers: launchers,
        open: { id, app, opened in
            try await supervisor.seamlessEndpoint(forLauncherOf: id, app: app, opened: opened)
        },
        log: { launcherLogger.notice("\($0, privacy: .public)") })
} catch {
    launcherService = nil
    logger.error(
        "osmatesd serves no launcher service: its job definition lacks \(UpdateBootstrap.launcherService, privacy: .public). \(String(describing: error), privacy: .public)"
    )
}
// osmates-remoted comes back while something of Remote is on.
if installed.own != .replaced {
    Task { await remote.start() }
}
// ssh reads OSMates' file before its ProxyCommand asks osmatesd anything.
Task {
    do {
        try await library.writeSSHConfiguration()
    } catch {
        logger.error("OSMates' ssh configuration cannot be written: \(String(describing: error), privacy: .public)")
    }
}

do {
    let listener = try DaemonListener(
        person: DaemonListener.Services(
            service: supervisor, jobs: jobs, access: PersonAccess(access, machines: supervisor), sessions: supervisor),
        coordinator: supervisor,
        openAgentSession: { hello in
            let (session, isNew) = try await access.openSession(hello)
            if isNew {
                logger.notice(
                    "Agent session of \(session.client.displayName, privacy: .public) (\(session.transport.rawValue, privacy: .public)) \(session.id.description, privacy: .public)"
                )
            }
            let gate = AgentGate(
                session: session, supervisor: supervisor, queue: jobs, access: access, files: hostFiles,
                protectedFolders: library.protectedFolders)
            return DaemonListener.Services(service: gate, jobs: gate, access: gate, sessions: gate, session: session)
        },
        whenAgentSessionsEnd: { handler in
            access.whenSessionEnds { session in
                await handler(session)
                await shareWatch.sessionEnded()
            }
        },
        networkObject: { networks.serialization(for: $0) },
        build: installed.own.signature,
        host: update,
        audit: trail,
        auditing: reader,
        recording: recorder,
        recordings: recordingReader,
        notices: notices,
        daemonLog: { since, limit in try ProcessLog.text(since: since, limit: limit) },
        commandLineClient: { pid in
            access.commandLineClient(pid).map { AuditActor(commandLine: $0.process, client: $0.client) }
        },
        startAtLogin: {
            logger.notice("The login job asked for the machines set to start at login")
            await loginStarts.request()
        },
        remote: DaemonListener.Remote(
            service: remote, helper: remote, devices: remote, deviceHelper: remote,
            pairedReference: { try await remote.pairedReference($0) },
            connect: { request, client in try await remote.connect(request, client: client) },
            clientAbove: { access.clientAbove($0) },
            open: { hello in
                let (session, info, attachment) = try await remote.open(hello)
                let gate = AgentGate(
                    session: session, supervisor: supervisor, queue: jobs, access: access, files: hostFiles,
                    protectedFolders: library.protectedFolders)
                return (
                    DaemonListener.Services(service: gate, jobs: gate, access: gate, sessions: gate, session: session),
                    info, { await remote.attachmentEnded(attachment) }
                )
            },
            helperConnected: { await remote.helperConnected() },
            helperEnded: { await remote.helperEnded() }, passkeys: remote, passkeyHelper: remote,
            views: supervisor, cloud: remote, cloudHelper: remote),
        credentials: supervisor,
        editions: editions,
        account: account,
        teamReports: teamReports,
        policy: policy,
        ciRunners: ciRunners,
        auditExports: auditExports,
        images: machineImages,
        launchers: launchers,
        exit: closeAndExit
    )
    // A build replaced in place runs under the job definition it was registered with until it is registered again.
    for (role, reason) in listener.unserved.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
        logger.error(
            "osmatesd serves no \(role.rawValue, privacy: .public) service: its job definition lacks \(role.machServiceName, privacy: .public). \(reason, privacy: .public)"
        )
    }
    logger.info("osmatesd is listening on its programs' Mach services")
    withExtendedLifetime((listener, termination, launcherService)) {
        dispatchMain()
    }
} catch {
    logger.fault("osmatesd cannot listen: \(String(describing: error), privacy: .public)")
    exit(EXIT_FAILURE)
}

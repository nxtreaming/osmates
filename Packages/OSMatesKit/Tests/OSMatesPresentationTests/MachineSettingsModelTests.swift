import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Settings window's model over the real supervisor with fakes (ADR-0079).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineSettingsModelTests {
    let launcher = FakeWorkerLauncher()
    let networks = FakeNetworkProvider()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let service: ForwardingService
    let jobs: JobQueue
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.settings.\(UUID().uuidString)")
    let rosettaAvailability: Locked<RosettaAvailability>

    init() {
        let rosettaAvailability = Locked(RosettaAvailability.installed)
        self.rosettaAvailability = rosettaAvailability
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)),
            rosettaAvailability: { rosettaAvailability.value })
        service = ForwardingService(supervisor)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    func machine(_ name: String = "dev") async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
    }

    // On the engine, at 200%.
    func windows(_ name: String = "dev", display: DisplaySpec = DisplaySpec(width: 2048, height: 1280, scale: 2))
        async throws -> MachineConfiguration
    {
        var machine = try await machine(name)
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.memorySize = 4 << 30
        machine.display = display
        try await store.update(machine)
        return machine
    }

    func run(_ machine: some ConfiguredMachine) async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func model(
        _ machine: some ConfiguredMachine, pane: MachineSettingsPane? = nil, registration: ServiceRegistration? = nil
    ) async throws -> MachineSettingsModel {
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: pane,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            registration: registration)
        #expect(await model.load())
        return model
    }

    @Test func hardwareIsEditableOnlyWhileStopped() async throws {
        let machine = try await machine()
        #expect(try await model(machine).isHardwareEditable)
        try await run(machine)
        let running = try await model(machine)
        #expect(!running.isHardwareEditable && running.isRunning)

        await running.setProcessors(4)
        #expect(running.error(of: .processors) as? ServiceError == .settingNeedsStoppedMachine("dev"))
    }

    // ADR-0064: its saved memory holds the hardware it was saved with.
    @Test func hardwareIsNotEditableWhileSuspended() async throws {
        let machine = try await machine()
        await store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))

        let model = try await model(machine)

        #expect(model.isSuspended && !model.isRunning && !model.isHardwareEditable)
        await model.setProcessors(4)
        #expect(model.error(of: .processors) as? ServiceError == .machineSuspended("dev"))
    }

    @Test func stepperRangesComeFromTheLimits() async throws {
        let model = try await model(try await machine())
        #expect(model.processorRange == 1...10)
        #expect(model.memoryRange.upperBound == 28 << 30)
    }

    // The memory field reads what a person types as `Formats` does for every size field.
    @Test func memoryTypedInTheFieldParsesAndRounds() {
        #expect(Formats.size(parsing: "8192 MB") == 8 << 30)
        #expect(Formats.size(parsing: "2.5") == (2 << 30) + (512 << 20))
        #expect(Formats.size(parsing: "1.0000001 GB") == 1 << 30)
        #expect(Formats.size(parsing: "lots") == nil && Formats.size(parsing: "0") == nil)
    }

    @Test func setsProcessorsAndMemory() async throws {
        let model = try await model(try await machine())

        await model.setMemory(3 << 30)
        await model.setProcessors(3)

        let changed = try await library.machine(named: "dev")
        #expect(changed.memorySize == 3 << 30 && changed.cpuCount == 3)
        #expect(model.configuration?.memorySize == 3 << 30 && model.configuration?.cpuCount == 3)
    }

    @Test func showsTheErrorUnderItsControl() async throws {
        let model = try await model(try await machine())

        await model.setProcessors(64)
        await model.setMemory(64 << 30)

        #expect(model.error(of: .processors) != nil && model.error(of: .memory) != nil)
        #expect(model.configuration?.cpuCount == 2 && model.configuration?.memorySize == 2 << 30)
        #expect(model.error(of: .network) == nil && model.failure == nil)
        await model.setProcessors(3)
        #expect(model.error(of: .processors) == nil)
    }

    // The library's networks of each kind, also one no machine runs, and not one a spec file's machine made with
    // settings of its own, which would refuse this machine at its start (ADR-0148).
    @Test func offersTheLibrarysNetworksOfEachKind() async throws {
        let web = try await machine("web")
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: web.name)
        _ = try await networks.acquire(NetworkSpec(name: "ci"))
        networks.run(NetworkSpec(name: "x", externalInterface: "utun4"))
        let model = try await model(try await machine())

        #expect(model.network == .nat)
        #expect(model.knownNetworks(.hostOnly) == ["lab"])
        #expect(model.knownNetworks(.shared) == ["ci"])

        await model.setNetwork(.shared(name: "build"))
        #expect(model.knownNetworks(.shared) == ["build", "ci"])
        await model.setNetwork(.shared(name: "lab"))
        #expect(model.error(of: .network) != nil && model.network == .shared(name: "build"))
    }

    // A kind's default name is never one another machine or a running network holds with other settings (ADR-0148).
    @Test func pickingAKindSkipsANameHeldOtherwise() async throws {
        let web = try await machine("web")
        _ = try await supervisor.change(.network(.shared(name: "host-only")), of: web.name)
        networks.run(NetworkSpec(name: "shared", externalInterface: "utun4"))
        let model = try await model(try await machine())

        #expect(model.network(for: .hostOnly) == .hostOnly(name: "host-only-2"))
        #expect(model.network(for: .shared) == .shared(name: "host-only"))
        await model.setNetwork(model.network(for: .hostOnly))

        #expect(model.error(of: .network) == nil)
        #expect(model.network == .hostOnly(name: "host-only-2"))
    }

    @Test func pickingAKindKeepsTheMachinesOwnName() async throws {
        let dev = try await machine()
        _ = try await supervisor.change(.network(.shared(name: "host-only")), of: dev.name)
        let model = try await model(dev)

        #expect(model.network(for: .hostOnly) == .hostOnly(name: "host-only"))
        await model.setNetwork(model.network(for: .hostOnly))
        #expect(model.error(of: .network) == nil && model.network == .hostOnly(name: "host-only"))
    }

    @Test func setsAHostOnlyNetwork() async throws {
        let machine = try await machine()
        let model = try await model(machine)

        await model.setNetwork(.hostOnly(name: "lab"))

        #expect(model.error(of: .network) == nil)
        #expect(model.network == .hostOnly(name: "lab"))
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .hostOnly(name: "lab"))
        #expect(model.knownNetworks(.hostOnly) == ["lab"] && model.knownNetworks(.shared).isEmpty)
    }

    @Test func displayUsesResizeDisplay() async throws {
        var machine = try await machine()
        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        let model = try await model(machine)

        await model.setDisplay(width: 1920, height: 1200, scale: 1)

        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 1920, height: 1200))
        #expect(service.calls("resizeDisplay") == 1)
        #expect(!model.displaySizes(screenWidth: 1512, screenHeight: 945).isEmpty)
    }

    // The Network pane lists forwards, and what the worker serves once the machine runs (ADR-0084).
    @Test func listsForwardsAndWhatTheWorkerServes() async throws {
        let machine = try await machine()
        let web = PortForward(hostPort: 18_080, guestPort: 80)
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(model.forwards.isEmpty)

        _ = try await supervisor.changeForwards(of: "dev", adding: [web], removing: [])
        try await eventually(timeout: .seconds(3)) { model.forwards == [ForwardStatus(forward: web, state: .stopped)] }

        let served = [ForwardStatus(forward: web, state: .listening, connections: 2)]
        control.forwardStatuses = served
        try await run(machine)
        try await eventually(timeout: .seconds(3)) { model.forwards == served }
    }

    @Test func clipboardForWindowsAndLinux() async throws {
        #expect(try await model(try await machine()).offersClipboard)
        #expect(try await model(try await windows("win")).offersClipboard)
    }

    // The panes disable what osmatesd refuses an agent sandbox, which still says why when asked (ADR-0082 point 12).
    @Test func anAgentSandboxKeepsItsClipboardSharesAndNetworkClosed() async throws {
        let machine = try await machine()
        #expect(!(try await model(machine)).isAgentSandbox)
        let sandbox = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "sbx", preset: .agentSandbox))
        let model = try await model(sandbox)
        #expect(model.isAgentSandbox && model.egress.policy.mode == .allowlist)

        await model.setClipboard(.both)
        await model.setEgressMode(.open)

        #expect(model.error(of: .clipboard) as? ServiceError == .agentSandbox(machine: "sbx", refused: .clipboard))
        #expect(model.error(of: .egress) as? ServiceError == .agentSandbox(machine: "sbx", refused: .openNetwork))
        let stored = try #require(await store.configurations[sandbox.id])
        #expect(stored.clipboard == .off && stored.egressPolicy.mode == .allowlist)
    }

    // Linux and macOS machines on Virtualization.framework take shares too (ADR-0082).
    @Test func sharesOnEveryLibraryMachine() async throws {
        let model = try await model(try await machine())
        #expect(model.offersShares && model.shares.isEmpty)
        #expect(model.shareName(for: URL(filePath: "/Users/me/src")) == "src")
        #expect(try await self.model(try await windows("win")).offersShares)
    }

    @Test func showsWhyTheGuestHasNotMountedAShare() async throws {
        let machine = try await machine()
        try await run(machine)
        control.sharesUnmounted = "its agent has not answered yet"
        let model = try await model(machine)

        await model.addShare(folder: URL(filePath: "/Users/me/src"))
        try await eventually(timeout: .seconds(3)) { model.shares.first?.unmounted != nil }
        #expect(model.shares.map(\.unmounted) == ["its agent has not answered yet"])
        #expect(model.shares.first?.problem == nil)
    }

    // A macOS machine's window sets its scale, and osmatesd refuses one from elsewhere (ADR-0048); a Linux machine's
    // is its own, as a Windows machine's is (ADR-0157).
    @Test func retinaOnWindowsAndLinux() async throws {
        var mac = try await machine()
        mac.operatingSystem = .macOS
        mac.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        try await store.update(mac)
        #expect(try await !model(mac).offersRetina)
        #expect(try await model(try await windows("win")).offersRetina)
        var linux = try await machine("deb")
        linux.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(linux)
        let model = try await model(linux)
        #expect(model.offersRetina)

        await model.setRetina(true)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "deb").display == DisplaySpec(width: 2560, height: 1600, scale: 2))
    }

    // The same points at the other scale, in the engine's steps of 8 pixels and within its 4088.
    @Test func retinaKeepsThePointsWithinTheEnginesRule() async throws {
        let model = try await model(try await windows(display: DisplaySpec(width: 2568, height: 1604, scale: 2)))

        await model.setRetina(false)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 1280, height: 802))
        var machine = try await library.machine(named: "dev")
        machine.display = DisplaySpec(width: 2560, height: 1440)
        try await store.update(machine)
        _ = await model.load()

        await model.setRetina(true)

        #expect(model.error(of: .display) == nil)
        #expect(try await library.machine(named: "dev").display == DisplaySpec(width: 5120, height: 2880, scale: 2))
    }

    @Test func showsAPendingShareAndItsDenial() async throws {
        let machine = try await windows(display: DisplaySpec(width: 2048, height: 1280))
        try await run(machine)
        let model = try await model(machine)
        control.settingDelay = .milliseconds(300)

        let adding = Task { await model.addShare(folder: URL(filePath: "/Users/me/Documents")) }
        try await eventually(timeout: .seconds(3)) { model.shares.first?.isApplying == true }
        #expect(model.shares.map(\.share.name) == ["Documents"])
        await adding.value
        #expect(model.shares.first?.isApplying == false)

        control.settingDelay = .zero
        control.settingRefusal = .shareUnavailable("The worker cannot open /Users/me/Desktop: not permitted")
        await model.addShare(folder: URL(filePath: "/Users/me/Desktop"))
        #expect(model.error(of: .newShare) != nil)
        #expect(!model.shares.contains { $0.share.name == "Desktop" })
    }

    @Test func loweringKeepAsksFirst() async throws {
        let machine = try await machine()
        for _ in 0..<3 {
            _ = try await supervisor.takeSnapshot(of: machine, origin: .schedule(.hourly), includingMemory: false)
        }
        let model = try await model(machine)

        await model.setKeep(1)
        let confirmation = try #require(model.keepConfirmation)
        #expect(confirmation == MachineSettingsModel.KeepConfirmation(keep: 1, deletes: 2))
        #expect(
            try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 3,
            "nothing goes before the person agrees")

        await model.confirmKeep(confirmation)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 1)
        #expect(model.policy.keep == 1)
    }

    // The pane asks for what deleting each snapshot frees, which vm_snapshots leaves out (ADR-0079 point 9).
    @Test func automaticSnapshotsSizeCountsOnlyAutomaticSnapshots() async throws {
        let machine = try await machine()
        let automatic = try await supervisor.takeSnapshot(
            of: machine, origin: .schedule(.hourly), includingMemory: false)
        let manual = try await supervisor.takeSnapshot(of: machine, origin: .manual, includingMemory: false)
        await store.setReclaimable(3 << 30, of: automatic.id)
        await store.setReclaimable(5 << 30, of: manual.id)

        let model = try await model(machine)
        #expect(model.automaticSnapshotsSize == 3 << 30)

        await store.setReclaimable(4 << 30, of: automatic.id)
        await model.setKeep(model.policy.keep + 1)
        #expect(model.error(of: .policy) == nil)
        #expect(model.automaticSnapshotsSize == 4 << 30, "the change lists the snapshots again")
    }

    // The Agents pane holds the setting: off at first, applied at once, and how many recordings the machine has
    // (ADR-0101, ADR-0107 point 6).
    @Test func agentsPaneHoldsTheRecordingSetting() async throws {
        let machine = try await machine()
        let store = FakeRecordingStore()
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: .agents,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            recordings: RecordingReader(store: store))
        #expect(await model.load())
        #expect(model.recording == .off && model.recordingCount == 0 && model.pane == .agents)
        await model.setRecording(.on)
        #expect(model.recording == .on && model.error(of: .recording) == nil)
        #expect(try await library.machine(named: machine.name).recording == .on)

        let id = RecordingID()
        let open = try RecordingIndexLine.open(
            at: .now, seq: 1, by: AuditActor(kind: .agent, session: "500@1"), machine: RecordedMachine(machine)
        ).line
        store.seed(id, machine: machine.id, files: [RecordingFiles.index: open])
        await model.refreshRecordings()
        #expect(model.recordingCount == 1 && model.recordingsProblem == nil)
        await model.setRecording(.video)
        #expect(model.recording == .video && model.error(of: .recording) == nil)
        #expect(try await library.machine(named: machine.name).recording == .video)
        await model.setRecording(.off)
        #expect(try await library.machine(named: machine.name).recording == nil)
    }

    // The pane's clients that may use the machine and what its creator may do, from osmatesd's permissions.
    @Test func listsTheAgentsThatMayUseTheMachine() async throws {
        let machine = try await machine()
        let client = AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent")
        let other = VirtualMachineID()
        let access = FakeAgentAccess(
            AgentPermissions(
                clients: [KnownClient(client: client, firstSeen: .now, lastSeen: .now)],
                grants: [
                    PermissionGrant(clientKey: client.key, target: .machine(machine.id), scopes: [.observe]),
                    PermissionGrant(clientKey: client.key, target: .machine(other), scopes: [.input]),
                ],
                creatorAccess: [CreatorAccess(machine: machine.id, client: client.key, scopes: [.observe])]))
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: .agents,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            access: access)
        #expect(await model.load())
        let agents = try #require(model.agents)
        #expect(agents.rows(on: machine.id).map(\.scopes) == [[.observe]])
        #expect(agents.creator(of: machine.id)?.client == client.key)
        var editor = agents.editor(target: .machine(machine.id))
        editor.client = client
        editor = agents.loaded(editor)
        editor.set(.input, true)
        #expect(await agents.save(&editor))
        // Only what changed is sent (ADR-0155 point 11).
        #expect(
            access.grants == [
                GrantRequest(
                    client: client.key, target: .machine(machine.id.description), scopes: [.input], duration: .day,
                    replacing: false)
            ])
    }

    // Programs in This Machine: one switch that grants the guest client snapshots always, or revokes it, kept out of
    // the agents' rows (ADR-0131).
    @Test func programsInThisMachine() async throws {
        let machine = try await machine()
        let guest = AgentClient.guest(of: machine.id, named: machine.name)
        let access = FakeAgentAccess(
            AgentPermissions(
                clients: [KnownClient(client: guest, firstSeen: .now, lastSeen: .now)],
                grants: [PermissionGrant(clientKey: guest.key, target: .machine(machine.id), scopes: [.snapshots])]))
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: .agents,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)),
            access: access)
        #expect(await model.load())
        await model.agents?.load()
        #expect(model.offersGuestRequests && model.guestRequests)
        #expect(model.agents?.rows(on: machine.id).isEmpty == true, "the switch, not a row")

        await model.setGuestRequests(false)
        #expect(access.revokes == [RevokeRequest(client: "guest", target: .machine(machine.id.description))])
        await model.setGuestRequests(true)
        #expect(
            access.grants == [
                GrantRequest(
                    client: "guest", target: .machine(machine.id.description), scopes: [.snapshots],
                    duration: .always, replacing: true)
            ])
    }

    // Any time, on either engine; the pane says when it holds: while the machine runs, not while it is paused
    // (ADR-0109).
    @Test func setsKeepsMacAwakeAndSaysWhenItHolds() async throws {
        let machine = try await machine()
        let model = try await model(machine, pane: .power)
        #expect(model.pane == .power && !model.keepsMacAwake && !model.isKeepingMacAwake)

        await model.setKeepsMacAwake(true)
        #expect(model.keepsMacAwake && model.error(of: .keepsMacAwake) == nil)
        #expect(!model.isKeepingMacAwake, "a stopped machine keeps nothing awake")
        #expect(try await library.machine(named: machine.name).keepsMacAwake == true)

        try await run(machine)
        let following = Task { await model.run() }
        defer { following.cancel() }
        try await eventually(timeout: .seconds(3)) { model.isKeepingMacAwake }
        try await supervisor.report(.paused, detail: nil, for: machine.id)
        try await eventually(timeout: .seconds(3)) { !model.isKeepingMacAwake }
        await model.setKeepsMacAwake(false)
        #expect(control.appliedChanges.last == .keepsMacAwake(false), "the worker takes it at once")
        #expect(try await library.machine(named: machine.name).keepsMacAwake == nil)
    }

    // Recorded only, at any time; a temporary machine and one with an owner cannot have it; the pane says when the
    // login item is missing, registers it and says why a Register failed (ADR-0123 point 2, ADR-0104).
    @Test func setsStartsAtLoginAndSaysWhenTheLoginItemIsMissing() async throws {
        let machine = try await machine()
        let daemon = FakeLaunchAgentControl(status: .enabled)
        let loginJob = FakeLaunchAgentControl(status: .notRegistered)
        let registration = ServiceRegistration(
            control: daemon, loginJob: loginJob, remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false,
            build: "build-1", openLoginItems: {}, whenRegistered: {})
        let model = try await model(machine, pane: .power, registration: registration)
        #expect(!model.startsAtLogin && model.canStartAtLogin && model.startAtLoginRefusal == nil)

        await model.setStartsAtLogin(true)
        #expect(model.startsAtLogin && model.error(of: .startsAtLogin) == nil)
        #expect(try await library.machine(named: machine.name).startsAtLogin == true)
        #expect(model.loginItemMissing && model.loginItemProblem == nil)
        loginJob.answer(.failed("launchd refused it"))
        await model.registerLoginJob()
        #expect(model.loginItemMissing)
        #expect(model.loginItemProblem?.description == "macOS didn't register OSMates' login item: launchd refused it")
        await model.registerLoginJob()
        #expect(loginJob.calls == ["register", "register"] && !model.loginItemMissing && model.loginItemProblem == nil)
        loginJob.set(.notRegistered)
        model.refreshLoginItem()
        #expect(model.loginItemMissing, "read again as the pane shows")
        daemon.set(.requiresApproval)
        model.refreshLoginItem()
        #expect(!model.loginItemMissing, "osmatesd itself waits for the person")

        try await run(machine)
        await model.setStartsAtLogin(false)
        #expect(!model.startsAtLogin && control.appliedChanges.isEmpty, "a running worker takes nothing")
        #expect(try await library.machine(named: machine.name).startsAtLogin == nil)

        for (name, refusal) in [("temp", StartAtLogin.temporaryRefusal), ("owned", StartAtLogin.ownedRefusal)] {
            var other = try await self.machine(name)
            if name == "temp" {
                other.isEphemeral = true
            } else {
                other.owner = MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 4242))
            }
            try await store.update(other)
            let refused = try await self.model(other, pane: .power)
            #expect(!refused.canStartAtLogin && refused.startAtLoginRefusal == refusal)
            await refused.setStartsAtLogin(true)
            #expect(refused.error(of: .startsAtLogin) as? ServiceError == .invalidInput(refusal))
            #expect(try await library.machine(named: name).startsAtLogin == nil)
        }
    }

    // Recorded only, at any time, and never for a temporary machine (ADR-0158).
    @Test func setsTheWatchdog() async throws {
        let machine = try await machine()
        let model = try await model(machine, pane: .power)
        #expect(!model.watchdog && model.canWatch && model.watchdogRefusal == nil)

        await model.setWatchdog(true)
        #expect(model.watchdog && model.error(of: .watchdog) == nil)
        #expect(try await library.machine(named: machine.name).watchdog == true)
        try await run(machine)
        await model.setWatchdog(false)
        #expect(!model.watchdog && control.appliedChanges.isEmpty, "a running worker takes nothing")
        #expect(try await library.machine(named: machine.name).watchdog == nil)

        var temporary = try await self.machine("temp")
        temporary.isEphemeral = true
        try await store.update(temporary)
        let refused = try await self.model(temporary, pane: .power)
        #expect(!refused.canWatch && refused.watchdogRefusal == Watchdog.temporaryRefusal)
        await refused.setWatchdog(true)
        #expect(refused.error(of: .watchdog) as? ServiceError == .invalidInput(Watchdog.temporaryRefusal))
        #expect(try await library.machine(named: "temp").watchdog == nil)
    }

    // ADR-0134 decision 8: Linux machines only, changed while stopped, with a line when the Mac lacks Rosetta, a
    // suspension with it cannot resume, or the guest did not set it up.
    @Test func setsRosettaOnlyForLinux() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(model.hasRosetta && !model.rosetta && model.rosettaNote == nil)

        await model.setRosetta(true)
        #expect(model.rosetta && model.error(of: .rosetta) == nil)
        #expect(try await library.machine(named: machine.name).rosetta == true)
        rosettaAvailability.withLock { $0 = .notInstalled }
        #expect(await model.load() && model.rosettaNote == .notInstalled)
        rosettaAvailability.withLock { $0 = .notSupported }
        #expect(await model.load() && model.rosettaNote == .notSupported)
        rosettaAvailability.withLock { $0 = .installed }

        try await run(machine)
        try await supervisor.record(.rosettaNotRegistered(reason: "no virtiofs\u{202E}gnp.exe"), for: machine.id)
        #expect(await model.load() && model.rosettaNote == .guestFailed(reason: "no virtiofs\\u{202e}gnp.exe"))
        await model.setRosetta(false)
        #expect(model.error(of: .rosetta) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(model.rosetta && control.appliedChanges.isEmpty, "a running worker takes nothing")

        var mac = try await self.machine("mac")
        mac.operatingSystem = .macOS
        try await store.update(mac)
        for other in [try await windows("win"), mac] {
            let model = try await self.model(other)
            #expect(!model.hasRosetta && model.rosettaNote == nil)
            await model.setRosetta(true)
            #expect(
                model.error(of: .rosetta) as? ServiceError
                    == .rosettaNotOnThisMachine(RosettaError.notOnThisMachine.description))
        }
    }

    // A Linux machine's, changed while stopped; absent shows as off (ADR-0167).
    @Test func setsSecureBootOnlyForLinuxWhileStopped() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        #expect(model.hasSecureBoot && !model.secureBoot)
        await model.setSecureBoot(true)
        #expect(model.secureBoot && model.error(of: .secureBoot) == nil)
        #expect(try await library.machine(named: machine.name).secureBoot == true)
        await model.setSecureBoot(false)
        #expect(!model.secureBoot)
        #expect(try await library.machine(named: machine.name).secureBoot == false)

        try await run(machine)
        await model.setSecureBoot(true)
        #expect(model.error(of: .secureBoot) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(!model.secureBoot && control.appliedChanges.isEmpty, "a running worker takes nothing")

        let windows = try await self.model(try await windows("win"))
        #expect(!windows.hasSecureBoot)
        await windows.setSecureBoot(true)
        #expect(
            windows.error(of: .secureBoot) as? ServiceError
                == .settingOutOfRange(SecureBootError.notOnThisMachine.description))
    }

    // A Linux machine with a display, changed while stopped (ADR-0157).
    @Test func setsAccelerationOnlyForLinuxWithADisplay() async throws {
        var machine = try await machine()
        let headless = try await model(machine)
        #expect(!headless.hasAcceleratedGraphics)
        await headless.setAcceleratedGraphics(true)
        #expect(
            headless.error(of: .acceleratedGraphics) as? ServiceError
                == .settingOutOfRange(AcceleratedGraphicsError.notOnThisMachine.description))

        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        let model = try await model(machine, pane: .display)
        #expect(model.hasAcceleratedGraphics && !model.acceleratedGraphics)
        await model.setAcceleratedGraphics(true)
        #expect(model.acceleratedGraphics && model.error(of: .acceleratedGraphics) == nil)
        #expect(try await library.machine(named: machine.name).acceleratedGraphics == true)

        try await run(machine)
        await model.setAcceleratedGraphics(false)
        #expect(model.error(of: .acceleratedGraphics) as? ServiceError == .settingNeedsStoppedMachine("dev"))
        #expect(model.acceleratedGraphics && control.appliedChanges.isEmpty, "a running worker takes nothing")

        let windows = try await self.model(try await windows("win"))
        #expect(!windows.hasAcceleratedGraphics)
    }

    // The Display pane offers the switch to a Linux machine with a display on the engine too (ADR-0193).
    @Test func offersAccelerationOnTheEngine() async throws {
        var engine = try await machine("engine")
        engine.chosenEngine = .hypervisor
        engine.processor = .standard
        engine.secureBoot = nil
        engine.display = DisplaySpec(width: 1600, height: 900)
        try await store.update(engine)
        let model = try await model(engine, pane: .display)
        #expect(model.hasAcceleratedGraphics && !model.acceleratedGraphics)
        await model.setAcceleratedGraphics(true)
        #expect(model.acceleratedGraphics && model.error(of: .acceleratedGraphics) == nil)
        let recorded = try await library.machine(named: "engine")
        #expect(recorded.acceleratedGraphics == true && recorded.engine == .hypervisor)
        #expect(!recorded.engineFacts.has.contains(.memorySnapshots), "its GPU saves no state")
    }

    @Test func aSuspensionWithRosettaOnAMacWithoutItStartsOnlyFromItsDisk() async throws {
        let machine = try await machine()
        _ = try await supervisor.change(.rosetta(true), of: machine.name)
        var saved = Suspension(savedAt: .now, hostBuild: "26A434", bytes: 3 << 30, flushed: true, networkPath: .direct)
        saved.rosetta = true
        await store.suspend(machine.id, saved)
        rosettaAvailability.withLock { $0 = .notInstalled }
        let model = try await model(machine)
        #expect(model.rosettaNote == .savedMemoryNeedsIt(.notInstalled))

        await store.suspend(
            machine.id,
            Suspension(savedAt: .now, hostBuild: "26A434", bytes: 3 << 30, flushed: true, networkPath: .direct))
        #expect(await model.load() && model.rosettaNote == .notInstalled)
    }

    @Test func restoresTheLastPanePerMachine() async throws {
        let machine = try await machine()
        let first = try await model(machine)
        #expect(first.pane == .hardware)
        first.pane = .network

        #expect(try await model(machine).pane == .network)
        memory.forget(besides: [])
        #expect(try await model(machine).pane == .hardware, "a deleted machine's pane goes")
    }

    @Test func aPaneLinkWinsOverTheLastPane() async throws {
        let machine = try await machine()
        let first = try await model(machine)
        first.pane = .network

        #expect(try await model(machine, pane: .sharing).pane == .sharing)
        #expect(try await model(machine).pane == .sharing)
    }

    @Test func followsChangesFromTheCLI() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }

        _ = try await supervisor.change(.cpuCount(5), of: "dev")

        try await eventually(timeout: .seconds(3)) { model.configuration?.cpuCount == 5 }
    }

    @Test func aDeletedMachineEndsTheRunWithoutAnAlert() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }

        try await supervisor.deleteMachine(named: "dev")

        await running.value
        #expect(model.isGone && model.failure == nil)
    }

    // As for a window restored after its machine was deleted.
    @Test func aMachineDeletedBeforeTheFirstLoadEndsTheRun() async throws {
        let machine = try await machine()
        try await supervisor.deleteMachine(named: "dev")
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))

        await model.run()

        #expect(model.isGone && !model.isLoaded && model.failure == nil)
    }

    @Test func waitsQuietlyWhileTheConnectionIsInterrupted() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        let asked = service.calls("events")
        let running = Task { await model.run() }
        defer { running.cancel() }
        try await eventually(timeout: .seconds(3)) { service.calls("events") >= asked + 2 }

        service.interrupt(with: TestFailure())
        try await eventually(timeout: .seconds(3)) { model.connectionProblem != nil }
        let tries = service.calls("status")
        try await eventually(timeout: .seconds(3)) { service.calls("status") >= tries + 3 }
        #expect(model.failure == nil && model.isLoaded && !model.isGone)
        _ = try await supervisor.change(.cpuCount(3), of: "dev")
        service.restart(as: supervisor)

        try await eventually(timeout: .seconds(3)) {
            model.connectionProblem == nil && model.configuration?.cpuCount == 3
        }
        #expect(model.failure == nil)
    }

    @Test func windowRequestsAreTakenOnce() {
        let requests = WindowRequests()
        let machine = VirtualMachineID()
        requests.requestPane(.network, of: machine)
        requests.requestSnapshotSheet(of: machine)
        #expect(requests.takePane(of: machine) == .network && requests.takePane(of: machine) == nil)
        #expect(requests.takeSnapshotSheet(of: machine) && !requests.takeSnapshotSheet(of: machine))
    }

    // A file opened with OSMates waits for the creator with its descriptor, and a newer one replaces it and closes the
    // older one's (ADR-0122).
    @Test func theNewestCreationFileWaitsAndIsTakenOnce() throws {
        let requests = WindowRequests()
        weak var older: FileHandle?
        weak var newer: FileHandle?
        try autoreleasepool {
            let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "a.iso")
            older = file.handle
            requests.requestCreation(OpenedFile(name: file.name, content: .installationFile(file, .iso)))
        }
        #expect(older != nil)
        let newerID = try autoreleasepool {
            let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "b.ipsw")
            newer = file.handle
            let opened = OpenedFile(name: file.name, content: .installationFile(file, .ipsw))
            requests.requestCreation(opened)
            return opened.id
        }
        #expect(older == nil && newer != nil)

        #expect(requests.creationFile?.id == newerID)
        autoreleasepool {
            #expect(requests.takeCreationFile()?.id == newerID)
        }
        #expect(newer == nil, "a creator that took it and dropped it closed it")
        #expect(requests.takeCreationFile() == nil && requests.creationFile == nil)
    }
}

import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

@testable import OSMatesXPC

// Every request DaemonRequestAuditTests keeps whole, and the replies and worker messages whose values matter.
@Suite struct MessageRoundTripTests {
    typealias Message = Codable & Equatable & Sendable

    @Test(arguments: try Self.messages())
    func crossesWhole(_ message: any Message) throws {
        try Self.expectCrossing(message)
    }

    static func expectCrossing<Sent: Message>(_ message: Sent) throws {
        let decoded = try MessageEnvelope.decode(Sent.self, from: MessageEnvelope.encode(message))
        #expect(decoded.body == message)
        #expect(decoded.attachment == nil)
    }

    static func messages() throws -> [any Message] {
        let daemon: [any Message] = DaemonRequestAuditTests.everything + (try requests())
        let replies: [any Message] = try replies()
        let worker: [any Message] = try workerRequests()
        let workerReplies: [any Message] = try workerReplies()
        let error = ServiceError.discHeldByGuest(
            machine: "dev", disc: "x.iso", system: .windows, change: .eject(drive: 1, force: false))
        return daemon + replies + worker + workerReplies + [error]
    }

    static let id = VirtualMachineID()
    static let hardware = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
    static let share = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"), readOnly: true)
    static let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
    static let session = AgentSessionID.process(
        MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100)))
    static let shutdownWait = ShutdownWait(
        work: .installingUpdates, percent: 19, since: Date(timeIntervalSince1970: 1_792_200_000))
    static let use = CredentialUse(
        host: CredentialHost(name: "api.github.com", port: 8443), place: .query(parameter: "access_token"))
    static let credentialValue = Data("ghp_4f2a9c0e1b7d".utf8)
    static let routes = CredentialRoutes(
        port: 49_200, hosts: [use.host], authority: Data([0x30, 1]), revocationList: Data([0x30, 2]))
    static let trustStates: [GuestTrustState] = [
        .trusted, .awaitingApproval, .removed, .unavailable(reason: "no tool"),
    ]

    static func policy() throws -> EgressPolicy {
        EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com"), try EgressRule("tcp host:22")])
    }

    // The values of a request's case beyond the one DaemonRequestAuditTests sends.
    static func requests() throws -> [DaemonRequest] {
        [
            .checkIn(id, worker: 42), .library(includingSpace: true), .info(machine: "dev", includingSpace: true),
            .reportStep(.finishing, worker: 10, machine: id),
            .resizeDisplay(machine: "win", display: 1, width: 2880, height: 1800, scale: nil),
            .changeSetting(.share(share), machine: "win"),
            .changeSetting(.egress(.replace(try policy())), machine: "dev"),
            .changeSetting(.network(.shared(name: "lab")), machine: "dev"),
            .changeSetting(.processorName("Lab CPU"), machine: "dev"),
            .changeSetting(.appLaunchers(false), machine: "win"),
            .setSeamless(machine: "win", on: false),
            .changeSetting(.disc(.insert(URL(filePath: "/Users/me/x.iso"), drive: 2, force: true)), machine: "dev"),
            .log(.egress, machine: "dev", limit: 10), .pause(id), .resume(id),
            .showWindow(machine: id), .events(after: 4, machine: "uefi-ids", wait: .seconds(30)),
            .sshEndpoint(machine: "dev", user: "other", renewHostKey: true),
            .stop(id, force: true, workspace: .discard, discardingMemory: false),
            .stop(id, force: false, workspace: .take, discardingMemory: true),
            .report(
                WorkerReport(.stopping, detail: "updates", shutdownWait: shutdownWait, worker: 42, endsWorker: true),
                machine: id),
            .report(
                WorkerReport(
                    .suspended, worker: 7,
                    suspension: Suspension(
                        savedAt: .now, hostBuild: nil, bytes: 1, flushed: false, networkPath: .direct)
                ), machine: id),
            .suspendMachine(named: "win"), .undoAgentSession(machine: "dev", expecting: UUID()),
            .changeRemoteSettings(RemoteSettingsChange(network: false)),
            .changeRemoteSettings(RemoteSettingsChange(local: false, network: true)),
            .record(.discInserted(drive: 1, name: "x.iso"), machine: id),
            .record(.discEjected(drive: 1, name: "x.iso", by: .guest), machine: id),
            .record(.discUnavailable(drive: 1, name: "x.iso", reason: "it is a link"), machine: id),
            .editSnapshot(machine: "dev", snapshot: "clean", SnapshotEdit(name: "fresh", isKept: true)),
            .listSnapshots(machine: "dev", includingReclaimableBytes: true),
            .addCredential(CredentialRequest(name: "gh", uses: [use], variable: "GH_TOKEN"), value: credentialValue),
            .changeCredential(
                name: "gh", CredentialChange(variable: .remove, uses: [use], value: true), value: credentialValue),
            .grantCredential(
                CredentialGrantRequest(
                    credential: "gh", machine: "dev", lifetime: .duration(seconds: 3600), includesClones: true)),
            .revokeCredential(name: "gh", from: .all),
            .credentialRoutes(gateway: try #require(IPAddress("fd00::1")), worker: 4242, machine: id),
            .admitCredentialFlow(sourcePort: 51_000, host: use.host, worker: 4242, machine: id),
        ]
    }

    static func replies() throws -> [DaemonReply] {
        let snapshot = UUID()
        let space = MachineSpace(
            bundle: SpaceUsage(logical: 70 << 30, allocated: 14 << 30),
            snapshots: [SnapshotSpace(id: snapshot, usage: SpaceUsage(logical: 64 << 30, allocated: 3 << 30))])
        let machine = MachineConfiguration(
            name: "dev-run", cpuCount: 2, memorySize: 2 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "me"),
            isEphemeral: true, owner: MachineOwner(processIdentifier: 77, startedAt: .now), ownedByRun: true)
        let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped)
        var processor = hardware
        processor.processor = .standard
        let agentSnapshot = SnapshotRecord(
            name: "Before claude-code", includesMemory: false,
            origin: .agentSession(
                AgentSessionMark(
                    clientKey: "k", clientName: "claude-code",
                    session: .process(MachineOwner(processIdentifier: 1, startedAt: .now)), startedAt: .now)),
            hardware: hardware)
        let definition = CredentialDefinition(name: "gh", uses: [use])
        let summary = CredentialSummary(
            definition,
            grants: [
                CredentialGrantSummary(
                    machine: "dev", machineID: VirtualMachineID(),
                    grant: CredentialGrant(credential: definition.id, expiry: .machineStop, includesClones: true),
                    at: .now)
            ])
        let installation = MachineAssignment(
            spec: VirtualMachineSpec(
                name: "win", cpuCount: 4, memorySize: 8 << 30,
                boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/m/nvram.bin")))),
            lock: URL(filePath: "/m/.x.creating/worker.lock"), installation: MachineAssignment.Installation())
        let setUp = MachineAssignment(
            spec: VirtualMachineSpec(
                name: "mac", cpuCount: 4, memorySize: 8 << 30,
                boot: .macOS(
                    MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux"))),
                provisioning: GuestProvisioning(fullName: "ana", user: "ana", password: "secret")),
            lock: URL(filePath: "/m/.x.creating/worker.lock"),
            installation: MachineAssignment.Installation(setUpStep: .installingGuestAgent))
        let stopping = CreationStatus(
            creation: MachineCreation(
                request: MachineRequest(
                    name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)),
            state: .inProgress(step: .stopping, job: nil))
        return [
            .library(LibraryListing(machines: [ListedMachine(status: status, configuration: machine, space: space)])),
            .library(LibraryListing(machines: [], creations: [stopping])),
            .info(MachineInfo(status: status, configuration: machine, space: space)),
            .snapshots([
                SnapshotDetails(
                    record: SnapshotRecord(name: "clean", includesMemory: false, hardware: hardware),
                    reclaimableBytes: 1 << 30, hasScreen: false, space: space.snapshot(snapshot))
            ]),
            .snapshots([
                SnapshotDetails(
                    record: SnapshotRecord(
                        name: "warm", includesMemory: true, hardware: processor, networkPath: .direct),
                    reclaimableBytes: nil, hasScreen: false)
            ]),
            .snapshots([
                SnapshotDetails(record: agentSnapshot, reclaimableBytes: 1 << 20, savedStateBytes: nil, hasScreen: true)
            ]),
            .status(
                ServiceStatus(
                    processIdentifier: 1, startedAt: .now, version: "1", runningNetworks: [],
                    host: HostCapacity(
                        processorCount: 8, memorySize: 16 << 30,
                        virtualization: EngineLimits(cpuCounts: 1...8, memorySizes: (1 << 30)...(16 << 30))),
                    backsUpMachines: true)),
            .assignment(installation), .assignment(setUp), .failure(.installationEnded("win's creation ended")),
            .bringBack([BringBack(name: "debian", step: .started, detail: "Resumed from memory.")]),
            .virtualMachines([VirtualMachineStatus(id: id, name: "win", state: .stopping, shutdownWait: shutdownWait)]),
            .events([
                VirtualMachineEvent(
                    sequence: 1, machine: id, name: "dev",
                    kind: .egressBlocked(EgressBlock(destination: "example.org", reason: .noRule, count: 3))),
                VirtualMachineEvent(sequence: 2, machine: id, name: "win", kind: .restarted(inARow: 2)),
                VirtualMachineEvent(sequence: 3, machine: id, name: "win", kind: .restarted(inARow: nil)),
                VirtualMachineEvent(
                    sequence: 4, machine: id, name: "win",
                    kind: .stopCodeShown(WindowsStopCode(name: "PHASE1_INITIALIZATION_FAILED", code: 0x32))),
            ]),
            .sshEndpoint(
                SSHEndpoint(
                    name: "dev", hostName: "dev", system: .linux, home: "/home/other",
                    addresses: [IPv4Address("192.168.64.5")].compactMap(\.self),
                    configuration: URL(filePath: "/Users/me/Library/Application Support/OSMates/SSH/config"))),
            .failure(.sshHostKeyChanged("dev")),
            .failure(.sessionSnapshotChanged(machine: "dev", latest: "Before codex, 2026-11-06 10:41")),
            .reverted(
                RevertResult(
                    status: VirtualMachineStatus(id: id, name: "dev", state: .stopped), savedBefore: agentSnapshot)),
            .screen(Data([1, 2])), .screen(nil),
            .resourceLimits(
                ResourceLimits(
                    cpuCounts: 2...12, memorySizes: (4 << 30)...(24 << 30), hostProcessors: 12, hostMemory: 24 << 30)),
            .credentials([summary]), .credential(summary), .credentialRoutes(routes),
            .seamless(SeamlessState(machine: "win", on: false, windows: 0, apps: 0, reason: "Nobody is signed in.")),
            .launcherIconsWanted(LauncherIconsWanted(wanted: [String(repeating: "b", count: 64)], launchers: ["a"])),
        ] + trustStates.map(DaemonReply.credentialTrust)
    }

    static func workerRequests() throws -> [WorkerRequest] {
        let client = InputCaller.client(UUID())
        let machine = VirtualMachineID()
        return [
            .resizeDisplay(display, display: 1),
            .startVideo(
                into: URL(
                    filePath: "/Users/me/Library/Application Support/OSMates/Recordings/m/rec-0123456789ab/video-1.mp4"),
                session: session, limits: VideoLimits(maxBytes: 1 << 30)),
            .stopVideo(session: session), .apply(.unshare(name: "work")), .applyEgress(try policy(), over: 3),
            .setSeamless(on: true, opening: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"), .seamlessState,
            .seamlessEndpoint(app: nil, opened: false), .apply(.appLaunchers(true)),
            .settleEgress, .pause, .resume, .activity, .memory, .powerOff, .suspend, .stop, .showWindow,
            .perform(
                [.keyDown(.shift), .buttonDown(.left, at: DisplayPoint(x: 3, y: 4))], by: client, origin: .agent,
                frame: FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)),
            .callerEnded(client), .callerEnded(.window), .callerEnded(.osmatesd),
            .setTrust(.install(authority: Data([0x30, 3]), approve: true)), .setCredentialRoutes(routes),
            .leaveSharedNetwork,
            .joinSharedNetwork(
                SharedNetworkJoin(
                    network: "lab", uplink: .tunnel(interface: "utun4"), lease: NetworkLease(networkName: "lab"),
                    keptSubnet: false)),
            .joinSharedNetwork(
                SharedNetworkJoin(network: "lab", uplink: .default, lease: nil, failure: "vmnet did not answer.")),
            .noteEgress([
                .credential(
                    host: use.host, method: "GET", target: "/user?access_token=x", status: 200, credentials: ["gh"],
                    decision: .allowed, reason: .credential, bytesOut: 1, bytesIn: 2, redactions: 1, misplaced: [],
                    machine: machine)
            ]),
        ]
    }

    static func workerReplies() throws -> [WorkerReply] {
        let policy = try policy()
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 8 << 30,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd"))))
        return [
            .suspendRefusal(.memoryRefused(.controllersWithoutDriver(["0000:00:05.0"]))),
            .seamless(SeamlessState(machine: "win", on: true, windows: 3, apps: 2)), .endpoint,
            .displayResize(
                DisplayResizeResult(
                    display: display,
                    outcome: .pending(reason: .noDriver(reason: "the display driver has not started")),
                    guest: GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2))),
            .video(
                VideoSummary(
                    bytes: 9, frames: 3, dropped: 1, duration: 2.5, width: 1280, height: 800, end: .failed,
                    problem: "x")),
            .video(nil), .shares([ShareStatus(share: share, problem: "the worker cannot open it")]),
            .egressSettled(AppliedEgress(policy: policy, revision: 4)),
            .egressStatus(
                EgressStatus(
                    policy: policy, path: .filtered, run: .filtered, allowed: 2, refused: 1,
                    lastRefusal: EgressBlock(destination: "example.org", port: 443, transport: .tcp, reason: .noRule))),
            .egressApplied(.detachedUntilRestart),
            .failure(.notPausedByPerson("dev", PauseReason.volumeFull(path: "/m/disk.img").description)),
            .activity(
                MachineActivity(
                    elapsed: .milliseconds(5_020), guestCPUs: 4, guestBusy: 0.034, macCPU: 0.123, watts: 0.42)),
            .activity(
                MachineActivity(elapsed: .milliseconds(5_000), guestCPUs: 1, guestBusy: 1, macCPU: 1, watts: nil)),
            .activity(nil),
            .memory(
                MachineMemory(
                    footprint: (8 << 30) + (300 << 20), peak: (8 << 30) + (365 << 20),
                    budget: MemoryBudget(for: spec), isOverBudget: false)),
            .memory(nil),
            .suspended(
                Suspension(
                    savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30,
                    flushed: true, networkPath: .direct)),
        ] + trustStates.map(WorkerReply.trust)
    }
}

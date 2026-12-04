import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing
import XPC

@testable import OSMatesXPC

@Suite struct MessageEnvelopeTests {
    @Test func roundTripsARequestWithoutAttachment() throws {
        let id = VirtualMachineID()
        let dictionary = try MessageEnvelope.encode(DaemonRequest.checkIn(id, worker: 42))
        let decoded = try MessageEnvelope.decode(DaemonRequest.self, from: dictionary)

        guard case .checkIn(let decodedID, let worker) = decoded.body else {
            Issue.record("Decoded \(decoded.body)")
            return
        }
        #expect(decodedID == id)
        #expect(worker == 42)
        #expect(decoded.attachment == nil)
    }

    // Sizes asked for and given, the backup setting and a run's clone's mark (ADR-0124).
    @Test func roundTripsBackupsAndSpace() throws {
        func roundTrip<Message: Codable>(_ message: Message) throws -> Message {
            try MessageEnvelope.decode(Message.self, from: MessageEnvelope.encode(message)).body
        }
        guard case .library(includingSpace: true) = try roundTrip(DaemonRequest.library(includingSpace: true)),
            case .info(machine: "dev", includingSpace: true) = try roundTrip(
                DaemonRequest.info(machine: "dev", includingSpace: true)),
            case .setMachineBackups(included: true) = try roundTrip(DaemonRequest.setMachineBackups(included: true))
        else {
            Issue.record("A request changed on its way.")
            return
        }
        let snapshot = UUID()
        let space = MachineSpace(
            bundle: SpaceUsage(logical: 70 << 30, allocated: 14 << 30),
            snapshots: [SnapshotSpace(id: snapshot, usage: SpaceUsage(logical: 64 << 30, allocated: 3 << 30))])
        let machine = MachineConfiguration(
            name: "dev-run", cpuCount: 2, memorySize: 2 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "me"),
            isEphemeral: true, owner: MachineOwner(processIdentifier: 77, startedAt: .now), ownedByRun: true)
        let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .stopped)
        let listing = LibraryListing(machines: [ListedMachine(status: status, configuration: machine, space: space)])
        guard case .library(let listed) = try roundTrip(DaemonReply.library(listing)) else {
            throw XPCTransportError.malformedMessage("")
        }
        #expect(listed == listing && listed.machines.first?.configuration?.ownedByRun == true)
        let info = MachineInfo(status: status, configuration: machine, space: space)
        guard case .info(let described) = try roundTrip(DaemonReply.info(info)) else {
            throw XPCTransportError.malformedMessage("")
        }
        #expect(described.space == space)
        let details = SnapshotDetails(
            record: SnapshotRecord(
                name: "clean", includesMemory: false,
                hardware: MachineHardware(
                    cpuCount: 2, memorySize: 2 << 30, diskSize: 64 << 30, display: nil)),
            reclaimableBytes: 1 << 30, hasScreen: false, space: space.snapshot(snapshot))
        guard case .snapshots(let listedDetails) = try roundTrip(DaemonReply.snapshots([details])) else {
            throw XPCTransportError.malformedMessage("")
        }
        #expect(listedDetails == [details])
        let service = ServiceStatus(
            processIdentifier: 1, startedAt: .now, version: "1", runningNetworks: [],
            host: HostCapacity(
                processorCount: 8, memorySize: 16 << 30,
                virtualization: EngineLimits(cpuCounts: 1...8, memorySizes: (1 << 30)...(16 << 30))),
            backsUpMachines: true)
        guard case .status(let decoded) = try roundTrip(DaemonReply.status(service)) else {
            throw XPCTransportError.malformedMessage("")
        }
        #expect(decoded.backsUpMachines)
    }

    @Test func carriesTheAttachmentUnchanged() throws {
        let object = xpc_string_create("serialised network")
        let spec = VirtualMachineSpec(
            name: "alpine",
            cpuCount: 1,
            memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: ""))
        )
        let assignment = MachineAssignment(
            spec: spec, sharedNetwork: NetworkLease(networkName: "lab"),
            protectedFolders: [URL(filePath: "/Users/me/Library/Application Support/OSMates/Machines")])
        let reply = DaemonReply.assignment(assignment)

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(reply, attachment: object))

        guard case .assignment(let carried) = decoded.body else { throw XPCTransportError.malformedMessage("") }
        #expect(carried == assignment)
        let attachment = try #require(decoded.attachment)
        #expect(xpc_equal(attachment, object))
    }

    // What an installation's end sends between osmatesd and its worker; its power-off is a forced stop's (ADR-0063).
    @Test func carriesAnInstallationAndItsEnd() throws {
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 8 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/m/nvram.bin"))))
        let assignment = MachineAssignment(
            spec: spec, lock: URL(filePath: "/m/.x.creating/worker.lock"),
            installation: MachineAssignment.Installation())

        let reply = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.assignment(assignment)))
        guard case .assignment(let carried) = reply.body else { throw XPCTransportError.malformedMessage("") }
        #expect(carried == assignment && carried.isInstallation)

        let refusal = try MessageEnvelope.decode(
            DaemonReply.self,
            from: MessageEnvelope.encode(DaemonReply.failure(.installationEnded("win's creation ended"))))
        guard case .failure(.installationEnded("win's creation ended")) = refusal.body else {
            throw XPCTransportError.malformedMessage("")
        }

        let stopping = CreationStatus(
            creation: MachineCreation(
                request: MachineRequest(
                    name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)),
            state: .inProgress(step: .stopping, job: nil))
        let listing = try MessageEnvelope.decode(
            DaemonReply.self,
            from: MessageEnvelope.encode(DaemonReply.library(LibraryListing(machines: [], creations: [stopping]))))
        guard case .library(let library) = listing.body else { throw XPCTransportError.malformedMessage("") }
        #expect(library.creations == [stopping])
    }

    // A macOS set-up's worker and its steps; a rejoin carries the last (ADR-0080).
    @Test func carriesASetUpAndItsSteps() throws {
        let spec = VirtualMachineSpec(
            name: "mac", cpuCount: 4, memorySize: 8 << 30,
            boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/m/hw"), auxiliaryStorage: URL(filePath: "/m/aux"))),
            provisioning: GuestProvisioning(fullName: "ana", user: "ana", password: "secret"))
        let assignment = MachineAssignment(
            spec: spec, lock: URL(filePath: "/m/.x.creating/worker.lock"),
            installation: MachineAssignment.Installation(setUpStep: .installingGuestAgent))
        let id = VirtualMachineID()

        let reply = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.assignment(assignment)))
        let step = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(DaemonRequest.reportStep(.finishing, worker: 10, machine: id)))

        guard case .assignment(let carried) = reply.body else { throw XPCTransportError.malformedMessage("") }
        #expect(carried == assignment && carried.installation?.setsUpMacOS == true)
        guard case .reportStep(.finishing, 10, id) = step.body else { throw XPCTransportError.malformedMessage("") }
    }

    // ADR-0093 point 3: the other build's enums are never read, so a body that does not decode is no error here.
    @Test func aMessageOfAnotherBuildIsAnsweredBeforeItsBodyIsRead() throws {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = "other"
        dictionary[MessageEnvelope.bodyKey] = xpc_data_create([0xFF, 0x00], 2)

        #expect(MessageEnvelope.peek(dictionary, build: MessageEnvelope.testBuild) == .otherBuild("other"))
        #expect(MessageEnvelope.peek(XPCDictionary(), build: MessageEnvelope.testBuild) == .otherBuild(""))
    }

    @Test func twoReplacedProcessesAreNotOneBuild() {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = AppBuild.replacedSignature

        #expect(
            MessageEnvelope.peek(dictionary, build: AppBuild.replacedSignature)
                == .otherBuild(AppBuild.replacedSignature))
    }

    @Test func aBootstrapMessageIsReadWhateverItsBuild() throws {
        let message = BootstrapMessages.message(.identity, build: "other")

        #expect(MessageEnvelope.peek(message, build: MessageEnvelope.testBuild) == .bootstrap("identity"))
        let ours = try MessageEnvelope.encode(DaemonRequest.status)
        #expect(MessageEnvelope.peek(ours, build: MessageEnvelope.testBuild) == .ours)
    }

    @Test func encodesSuspendRefusalAndBringBackStatus() throws {
        let refusal = WorkerReply.suspendRefusal(.memoryRefused(.controllersWithoutDriver(["0000:00:05.0"])))
        guard
            case .suspendRefusal(let decoded) = try MessageEnvelope.decode(
                WorkerReply.self, from: MessageEnvelope.encode(refusal)
            ).body
        else { throw XPCTransportError.malformedMessage("") }
        #expect(decoded == .memoryRefused(.controllersWithoutDriver(["0000:00:05.0"])))

        let machines = [BringBack(name: "debian", step: .started, detail: "Resumed from memory.")]
        guard
            case .bringBack(let back) = try MessageEnvelope.decode(
                DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.bringBack(machines))
            ).body
        else { throw XPCTransportError.malformedMessage("") }
        #expect(back == machines)
    }

    @Test func rejectsAMessageWithoutBody() {
        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = MessageEnvelope.testBuild

        #expect(throws: XPCTransportError.self) { try MessageEnvelope.decode(DaemonRequest.self, from: dictionary) }
    }

    @Test func carriesServiceErrors() throws {
        let id = VirtualMachineID()
        let dictionary = try MessageEnvelope.encode(DaemonReply.failure(.alreadyRunning(id)))

        guard case .failure(let error) = try MessageEnvelope.decode(DaemonReply.self, from: dictionary).body else {
            Issue.record("Expected a failure")
            return
        }
        #expect(error == .alreadyRunning(id))
    }

    @Test func roundTripsDisplayResizes() throws {
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let request = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(
                DaemonRequest.resizeDisplay(machine: "win", display: 1, width: 2880, height: 1800, scale: nil)))
        guard case .resizeDisplay(let machine, let index, let width, let height, let scale) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        #expect(machine == "win" && index == 1 && width == 2880 && height == 1800 && scale == nil)

        let result = DisplayResizeResult(
            display: display, outcome: .pending(reason: .noDriver(reason: "the display driver has not started")),
            guest: GuestDisplayState(width: 2880, height: 1800, dpi: 96, scale: 2))
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.displayResize(result)))
        guard case .displayResize(let decodedResult) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(decodedResult == result)
        let forwarded = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.resizeDisplay(display, display: 1)))
        guard case .resizeDisplay(let worker, let workerIndex) = forwarded.body else {
            Issue.record("Decoded \(forwarded.body)")
            return
        }
        #expect(worker == display && workerIndex == 1)
    }

    // A recording's video goes to the worker with its file, session and limits, and its summary back (ADR-0101).
    @Test func roundTripsARecordingsVideo() throws {
        let file = URL(
            filePath: "/Users/me/Library/Application Support/OSMates/Recordings/m/rec-0123456789ab/video-1.mp4")
        let session = AgentSessionID.process(
            MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100)))
        let limits = VideoLimits(maxBytes: 1 << 30)
        let start = try MessageEnvelope.decode(
            WorkerRequest.self,
            from: MessageEnvelope.encode(WorkerRequest.startVideo(into: file, session: session, limits: limits)))
        guard case .startVideo(let decodedFile, let decodedSession, let decodedLimits) = start.body else {
            Issue.record("Decoded \(start.body)")
            return
        }
        #expect(decodedFile == file && decodedSession == session && decodedLimits == limits)
        let stop = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.stopVideo(session: session)))
        guard case .stopVideo(session) = stop.body else {
            Issue.record("Decoded \(stop.body)")
            return
        }
        let summary = VideoSummary(
            bytes: 9, frames: 3, dropped: 1, duration: 2.5, width: 1280, height: 800, end: .failed, problem: "x")
        for sent in [summary, nil] {
            let reply = try MessageEnvelope.decode(
                WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.video(sent)))
            guard case .video(let decoded) = reply.body else {
                Issue.record("Decoded \(reply.body)")
                return
            }
            #expect(decoded == sent)
        }
    }

    // Shares go as settings, and their statuses back from the worker (ADR-0043).
    @Test func roundTripsShareChangesAndStatuses() throws {
        let share = SharedFolder(name: "work", folder: URL(filePath: "/Users/me/work"), readOnly: true)
        let request = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.changeSetting(.share(share), machine: "win"))
        )
        guard case .changeSetting(.share(let decoded), let machine) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        #expect(decoded == share && machine == "win")
        let unshare = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.apply(.unshare(name: "work"))))
        guard case .apply(.unshare(let name)) = unshare.body else {
            Issue.record("Decoded \(unshare.body)")
            return
        }
        #expect(name == "work")
        let statuses = [ShareStatus(share: share, problem: "the worker cannot open it")]
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.shares(statuses)))
        guard case .shares(let decodedStatuses) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(decodedStatuses == statuses)
    }

    // An egress edit, how it applied, the run's status, the new events, the egress log, the restart and a run's machine
    // (ADR-0086).
    @Test func egressEditAppliedStatusEventsLogSourceRestartAndRunMachineRoundTrip() throws {
        let policy = EgressPolicy(
            mode: .allowlist, rules: [try EgressRule("example.com"), try EgressRule("tcp host:22")])
        let change = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(DaemonRequest.changeSetting(.egress(.replace(policy)), machine: "dev")))
        guard case .changeSetting(.egress(.replace(let decoded)), "dev") = change.body else {
            Issue.record("Decoded \(change.body)")
            return
        }
        #expect(decoded == policy)
        let apply = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.applyEgress(policy, over: 3)))
        guard case .applyEgress(let applied, over: 3) = apply.body else {
            Issue.record("Decoded \(apply.body)")
            return
        }
        #expect(applied == policy)
        let settle = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.settleEgress))
        guard case .settleEgress = settle.body else {
            Issue.record("Decoded \(settle.body)")
            return
        }
        let settled = try MessageEnvelope.decode(
            WorkerReply.self,
            from: MessageEnvelope.encode(WorkerReply.egressSettled(AppliedEgress(policy: policy, revision: 4))))
        guard case .egressSettled(let back) = settled.body else {
            Issue.record("Decoded \(settled.body)")
            return
        }
        #expect(back == AppliedEgress(policy: policy, revision: 4))
        let status = EgressStatus(
            policy: policy, path: .filtered, run: .filtered, allowed: 2, refused: 1,
            lastRefusal: EgressBlock(destination: "example.org", port: 443, transport: .tcp, reason: .noRule))
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.egressStatus(status)))
        guard case .egressStatus(let back) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(back == status)
        let answer = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.egressApplied(.detachedUntilRestart)))
        guard case .egressApplied(.detachedUntilRestart) = answer.body else {
            Issue.record("Decoded \(answer.body)")
            return
        }
        let log = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.log(.egress, machine: "dev", limit: 10)))
        guard case .log(.egress, "dev", 10) = log.body else {
            Issue.record("Decoded \(log.body)")
            return
        }
        let restart = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.restartMachine(named: "dev")))
        guard case .restartMachine("dev") = restart.body else {
            Issue.record("Decoded \(restart.body)")
            return
        }
        #expect(DaemonRequest.restartMachine(named: "dev").allowedCallers == [.app, .person, .worker])
        let event = VirtualMachineEvent(
            sequence: 1, machine: VirtualMachineID(), name: "dev",
            kind: .egressBlocked(EgressBlock(destination: "example.org", reason: .noRule, count: 3)))
        let events = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.events([event])))
        guard case .events(let decodedEvents) = events.body else {
            Issue.record("Decoded \(events.body)")
            return
        }
        #expect(decodedEvents == [event])
        let machine = VirtualMachineID()
        let run = RunResult(
            clone: "dev-run-1", machine: machine, exit: GuestProcessState(isRunning: false, exitCode: 0), copiedOut: [])
        let encoded = try JSONEncoder().encode(run)
        #expect(try JSONDecoder().decode(RunResult.self, from: encoded).machine == machine)
    }

    // The person's pause goes to osmatesd and on to the worker, and a refusal to resume comes back (ADR-0048).
    @Test func roundTripsPauseAndResume() throws {
        let id = VirtualMachineID()
        let pause = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.pause(id)))
        let resume = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.resume(id)))
        guard case .pause(let paused) = pause.body, case .resume(let resumed) = resume.body else {
            Issue.record("Decoded \(pause.body) and \(resume.body)")
            return
        }
        #expect(paused == id && resumed == id)
        for request in [WorkerRequest.pause, .resume] {
            let decoded = try MessageEnvelope.decode(WorkerRequest.self, from: MessageEnvelope.encode(request))
            switch (request, decoded.body) {
            case (.pause, .pause), (.resume, .resume): break
            default: Issue.record("Decoded \(decoded.body)")
            }
        }
        let refusal = ServiceError.notPausedByPerson(id, PauseReason.volumeFull(path: "/m/disk.img").description)
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.failure(refusal)))
        guard case .failure(let error) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(error == refusal)
    }

    // A running engine machine's activity, or the worker's nil when it cannot tell (ADR-0076).
    @Test func roundTripsActivity() throws {
        let request = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.activity))
        guard case .activity = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        let activity = MachineActivity(
            elapsed: .milliseconds(5_020), guestCPUs: 4, guestBusy: 0.034, macCPU: 0.123, watts: 0.42)
        for sent in [
            activity, nil,
            MachineActivity(elapsed: .milliseconds(5_000), guestCPUs: 1, guestBusy: 1, macCPU: 1, watts: nil),
        ] {
            let reply = try MessageEnvelope.decode(
                WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.activity(sent)))
            guard case .activity(let decoded) = reply.body else {
                Issue.record("Decoded \(reply.body)")
                return
            }
            #expect(decoded == sent)
        }
    }

    // osmatesd names a client's caller to the worker beside the input's origin, and its end; showWindow goes on to the
    // worker (ADR-0074, ADR-0077 point 9).
    @Test func carriesTheCallerAndItsEnd() throws {
        let client = InputCaller.client(UUID())
        let actions: [InputAction] = [.keyDown(.shift), .buttonDown(.left, at: DisplayPoint(x: 3, y: 4))]
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)
        let perform = try MessageEnvelope.decode(
            WorkerRequest.self,
            from: MessageEnvelope.encode(WorkerRequest.perform(actions, by: client, origin: .agent, frame: frame)))
        let ended = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.callerEnded(client)))
        let shows = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.showWindow))
        guard case .perform(let performed, let caller, let origin, frame) = perform.body,
            case .callerEnded(let endedCaller) = ended.body, case .showWindow = shows.body
        else {
            Issue.record("Decoded \(perform.body), \(ended.body) and \(shows.body)")
            return
        }
        #expect(performed == actions && caller == client && origin == .agent && endedCaller == client)
        for caller in [InputCaller.window, .osmatesd] {
            let decoded = try MessageEnvelope.decode(
                WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.callerEnded(caller)))
            guard case .callerEnded(caller) = decoded.body else {
                Issue.record("Decoded \(decoded.body)")
                return
            }
        }
        let id = VirtualMachineID()
        let request = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.showWindow(machine: id)))
        guard case .showWindow(id) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
    }

    // A running machine's worker memory, or nil before its first read (ADR-0149).
    @Test func roundTripsMemory() throws {
        let request = try MessageEnvelope.decode(WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.memory))
        guard case .memory = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 8 << 30,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd"))))
        let memory = MachineMemory(
            footprint: (8 << 30) + (300 << 20), peak: (8 << 30) + (365 << 20), budget: MemoryBudget(for: spec),
            isOverBudget: false)
        for sent in [memory, nil] {
            let reply = try MessageEnvelope.decode(
                WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.memory(sent)))
            guard case .memory(let decoded) = reply.body else {
                Issue.record("Decoded \(reply.body)")
                return
            }
            #expect(decoded == sent)
        }
    }

    // A machine's events by its name or identifier, also once osmatesd no longer lists it (ADR-0035).
    @Test func roundTripsEventsOfAMachineByName() throws {
        let request = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(DaemonRequest.events(after: 4, machine: "uefi-ids", wait: .seconds(30))))
        guard case .events(4, "uefi-ids", let wait) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        #expect(wait == .seconds(30))
    }

    @Test func roundTripsSSHEndpoints() throws {
        let request = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(DaemonRequest.sshEndpoint(machine: "dev", user: "other", renewHostKey: true)))
        guard case .sshEndpoint("dev", "other", true) = request.body else {
            Issue.record("Decoded \(request.body)")
            return
        }
        let endpoint = SSHEndpoint(
            name: "dev", hostName: "dev", system: .linux, home: "/home/other",
            addresses: [IPv4Address("192.168.64.5")].compactMap(\.self),
            configuration: URL(filePath: "/Users/me/Library/Application Support/OSMates/SSH/config"))
        let reply = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.sshEndpoint(endpoint)))
        guard case .sshEndpoint(let decoded) = reply.body else {
            Issue.record("Decoded \(reply.body)")
            return
        }
        #expect(decoded == endpoint)
        let changed = ServiceError.sshHostKeyChanged("dev")
        let failure = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.failure(changed)))
        guard case .failure(let error) = failure.body else {
            Issue.record("Decoded \(failure.body)")
            return
        }
        #expect(error == changed)
    }
}

// Forced stops, the wait for Windows and the restarts it reports (ADR-0060).
extension MessageEnvelopeTests {
    @Test func roundTripsForcedStopsAndShutdownWaits() throws {
        let id = VirtualMachineID()
        let wait = ShutdownWait(
            work: .installingUpdates, percent: 19, since: Date(timeIntervalSince1970: 1_792_200_000))
        let stop = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(
                DaemonRequest.stop(id, force: true, workspace: .discard, discardingMemory: false)))
        let report = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(
                DaemonRequest.report(
                    WorkerReport(.stopping, detail: "updates", shutdownWait: wait, worker: 42, endsWorker: true),
                    machine: id)))
        let powerOff = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.powerOff))
        guard case .stop(let stopped, let force, .discard, false) = stop.body,
            case .report(let reported, let machine) = report.body,
            reported.state == .stopping, reported.detail == "updates", reported.worker == 42, reported.endsWorker,
            case .powerOff = powerOff.body
        else {
            Issue.record("Decoded \(stop.body), \(report.body) and \(powerOff.body)")
            return
        }
        #expect(stopped == id && force && machine == id && reported.shutdownWait == wait)
        let status = VirtualMachineStatus(id: id, name: "win", state: .stopping, shutdownWait: wait)
        let listed = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.virtualMachines([status])))
        guard case .virtualMachines(let statuses) = listed.body else {
            Issue.record("Decoded \(listed.body)")
            return
        }
        #expect(statuses == [status])
        let events: [VirtualMachineEvent] = [
            VirtualMachineEvent(sequence: 1, machine: id, name: "win", kind: .restarted(inARow: 2)),
            VirtualMachineEvent(sequence: 2, machine: id, name: "win", kind: .restarted(inARow: nil)),
            VirtualMachineEvent(
                sequence: 3, machine: id, name: "win",
                kind: .stopCodeShown(WindowsStopCode(name: "PHASE1_INITIALIZATION_FAILED", code: 0x32))),
        ]
        let replied = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.events(events)))
        guard case .events(let decoded) = replied.body else {
            Issue.record("Decoded \(replied.body)")
            return
        }
        #expect(decoded == events)
    }
}

// A file handed to osmatesd travels as a descriptor (ADR-0047).
extension MessageEnvelopeTests {
    @Test func carriesAFileDescriptorAttachment() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-handed-\(UUID().uuidString)")
        try Data("installation media".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = HandedFile(handle: try FileHandle(forReadingFrom: url), name: "Win11_Arm64.iso")
        let request = DaemonRequest.inspectDiskImage(name: file.name)

        let decoded = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(request, attachment: MessageEnvelope.attachment(for: file)))
        let received = try MessageEnvelope.handedFile(from: decoded.attachment, name: "Win11_Arm64.iso")

        #expect(received.handle.fileDescriptor != file.handle.fileDescriptor, "the receiver has a duplicate")
        try received.handle.seek(toOffset: 0)
        #expect(try received.handle.readToEnd() == Data("installation media".utf8))
        #expect(received.name == "Win11_Arm64.iso")
    }

    @Test func refusesAnAttachmentOfAnotherType() throws {
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedFile(from: xpc_string_create("not a file"), name: "Win11_Arm64.iso")
        }
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedFile(from: nil, name: "Win11_Arm64.iso")
        }
    }
}

// A stream to a guest's port comes back in a reply as its socket's descriptor (ADR-0084).
extension MessageEnvelopeTests {
    @Test func carriesASocketInAReply() throws {
        var descriptors: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let sent = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)

        let decoded = try MessageEnvelope.decode(
            DaemonReply.self,
            from: MessageEnvelope.encode(DaemonReply.guestStream, attachment: MessageEnvelope.attachment(for: sent)))
        let received = try MessageEnvelope.socket(from: decoded.attachment)

        #expect(received.fileDescriptor != sent.fileDescriptor, "the receiver has a duplicate")
        try received.write(contentsOf: Data("SSH-2.0".utf8))
        #expect(try peer.read(upToCount: 7) == Data("SSH-2.0".utf8))
    }

    @Test func refusesADescriptorThatIsNoSocket() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-not-a-socket-\(UUID().uuidString)")
        try Data("x".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.socket(from: MessageEnvelope.attachment(for: file))
        }
        #expect(throws: XPCTransportError.self) { try MessageEnvelope.socket(from: xpc_string_create("socket")) }
        #expect(throws: XPCTransportError.self) { try MessageEnvelope.socket(from: nil) }
    }
}

// A suspend, osmatesd's stop through the worker, and a stop that discards a suspended machine's memory (ADR-0064).
extension MessageEnvelopeTests {
    @Test func encodesSuspendAndStopForTheWorker() throws {
        let suspension = Suspension(
            savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
            networkPath: .direct)
        let suspend = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.suspend))
        let stop = try MessageEnvelope.decode(WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.stop))
        let reply = try MessageEnvelope.decode(
            WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.suspended(suspension)))

        guard case .suspend = suspend.body, case .stop = stop.body, case .suspended(let decoded) = reply.body else {
            Issue.record("Decoded \(suspend.body), \(stop.body) and \(reply.body)")
            return
        }
        #expect(decoded == suspension)
    }

    @Test func encodesSuspendMachineAndAStopThatDiscards() throws {
        let id = VirtualMachineID()
        let suspend = try MessageEnvelope.decode(
            DaemonRequest.self, from: MessageEnvelope.encode(DaemonRequest.suspendMachine(named: "win")))
        let stop = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(DaemonRequest.stop(id, force: false, workspace: .take, discardingMemory: true))
        )
        let report = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(
                DaemonRequest.report(
                    WorkerReport(
                        .suspended, worker: 7,
                        suspension: Suspension(
                            savedAt: .now, hostBuild: nil, bytes: 1, flushed: false, networkPath: .direct)),
                    machine: id)))

        guard case .suspendMachine("win") = suspend.body, case .stop(id, false, .take, true) = stop.body,
            case .report(let reported, id) = report.body
        else {
            Issue.record("Decoded \(suspend.body), \(stop.body) and \(report.body)")
            return
        }
        #expect(reported.state == .suspended && reported.suspension?.bytes == 1)
    }
}

// Another app's machine travels as an array of descriptors in its files' order, with its entries (ADR-0117).
extension MessageEnvelopeTests {
    static func source(_ count: Int) throws -> HandedSource {
        let files = try (0..<count).map { index in
            let url = FileManager.default.temporaryDirectory.appending(path: "osmates-source-\(UUID().uuidString)")
            try Data("file \(index)".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return HandedFile(handle: try FileHandle(forReadingFrom: url), name: "disk-\(index).vmdk")
        }
        return HandedSource(
            folder: "/Users/me/Windows 11", chosen: files.first?.name,
            entries: files.map(\.name) + ["Windows 11.vmx.lck"], files: files)
    }

    @Test(arguments: [3, 1024]) func carriesASourceOfDescriptors(_ count: Int) throws {
        HandedFiles.raiseOpenFileLimit()
        let source = try Self.source(count)
        defer { source.closeAll() }
        let shape = HandedSourceShape(source)
        let request = DaemonRequest.startJob(.resumeCreation("win"), source: shape)
        let decoded = try MessageEnvelope.decode(
            DaemonRequest.self,
            from: MessageEnvelope.encode(request, attachment: MessageEnvelope.attachment(for: source)))
        let received = try MessageEnvelope.handedSource(from: decoded.attachment, shape: shape)
        defer { received.closeAll() }
        #expect(received.entries == source.entries && received.chosen == source.chosen)
        #expect(received.folder == source.folder && received.files.map(\.name) == source.files.map(\.name))
        try received.files[count - 1].handle.seek(toOffset: 0)
        #expect(try received.files[count - 1].handle.readToEnd() == Data("file \(count - 1)".utf8))
    }

    @Test func refusesMoreThan1024DescriptorsOrAnotherCount() throws {
        let source = try Self.source(2)
        defer { source.closeAll() }
        var shape = HandedSourceShape(source)
        shape.files = (0...1024).map { "d\($0)" }
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedSource(from: MessageEnvelope.attachment(for: source), shape: shape)
        }
        shape.files = ["one"]
        #expect(throws: XPCTransportError.self) {
            try MessageEnvelope.handedSource(from: MessageEnvelope.attachment(for: source), shape: shape)
        }
    }

    // ADR-0077 point 10, ADR-0150 point 6.
    @Test func roundTripsAnUndoARemoteChangeAndTheirRefusal() throws {
        func roundTrip<Message: Codable>(_ message: Message) throws -> Message {
            try MessageEnvelope.decode(Message.self, from: MessageEnvelope.encode(message)).body
        }
        let snapshot = UUID()
        guard
            case .undoAgentSession(let machine, let expected) = try roundTrip(
                DaemonRequest.undoAgentSession(machine: "dev", expecting: snapshot))
        else {
            Issue.record("not an undo")
            return
        }
        #expect(machine == "dev" && expected == snapshot)
        for change in [
            RemoteSettingsChange(local: true), RemoteSettingsChange(network: false),
            RemoteSettingsChange(local: false, network: true),
        ] {
            guard case .changeRemoteSettings(let decoded) = try roundTrip(DaemonRequest.changeRemoteSettings(change))
            else {
                Issue.record("not a Remote change")
                continue
            }
            #expect(decoded == change)
        }
        let refusal = ServiceError.sessionSnapshotChanged(machine: "dev", latest: "Before codex, 2026-11-06 10:41")
        guard case .failure(let error) = try roundTrip(DaemonReply.failure(refusal)) else {
            Issue.record("not a failure")
            return
        }
        #expect(error == refusal)
    }

    // ADR-0152: a disc's change and its events cross to osmatesd and the worker whole.
    @Test func roundTripsADiscChangeAndItsEvents() throws {
        func roundTrip<Message: Codable>(_ message: Message) throws -> Message {
            try MessageEnvelope.decode(Message.self, from: MessageEnvelope.encode(message)).body
        }
        let change = MachineSettingChange.disc(.insert(URL(filePath: "/Users/me/x.iso"), drive: 2, force: true))
        guard
            case .changeSetting(let decoded, let machine) = try roundTrip(
                DaemonRequest.changeSetting(change, machine: "dev"))
        else {
            Issue.record("not a setting change")
            return
        }
        #expect(decoded == change && machine == "dev")
        let id = VirtualMachineID()
        for kind: VirtualMachineEvent.Kind in [
            .discInserted(drive: 1, name: "x.iso"), .discEjected(drive: 1, name: "x.iso", by: .guest),
            .discUnavailable(drive: 1, name: "x.iso", reason: "it is a link"),
        ] {
            guard case .record(let event, let target) = try roundTrip(DaemonRequest.record(kind, machine: id)) else {
                Issue.record("not a record")
                continue
            }
            #expect(event == kind && target == id)
        }
        let held = ServiceError.discHeldByGuest(
            machine: "dev", disc: "x.iso", system: .windows, change: .eject(drive: 1, force: false))
        #expect(try roundTrip(held) == held)
    }
}

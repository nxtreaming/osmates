import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd's own boundary, below whatever `osmates mcp` lists or filters (ADR-0077).
@Suite(.timeLimit(.minutes(1))) struct AgentGateTests {
    let world = AgentWorld()

    // What a new client is asked first.
    enum Asked: Sendable {
        case grant(AgentScope)
        case newMachines
        case copy(CopyQuestion.Direction)
    }

    // A call, what a new client is asked for it first, and whether it takes the machine's lease once allowed; nil leaves
    // that to a test of its own.
    struct Call: Sendable {
        var name: String
        var asked: Asked
        var leases: Bool?
        var body: @Sendable (AgentGate, MachineConfiguration) async throws -> Void
    }

    static let process = GuestProcessRequest(["id"])
    static let calls: [Call] = [
        Call(name: "info", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.info(of: machine.name)
        },
        Call(name: "screenshot", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.screenshot(of: machine.id)
        },
        Call(name: "display state", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.displayState(of: machine.id)
        },
        Call(name: "wait for display", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.waitForDisplay(of: machine.id, until: .stable(quiet: .zero), timeout: .zero)
        },
        Call(name: "wait for agent", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.waitForGuestAgent(of: machine.id, upTo: .zero)
        },
        Call(name: "thumbnail", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.thumbnail(of: machine.id)
        },
        Call(name: "snapshots", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.snapshots(of: machine.name, includingReclaimableBytes: false)
        },
        Call(name: "snapshot screen", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.snapshotScreen("x", of: machine.name)
        },
        Call(name: "resource limits", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.resourceLimits(of: machine.name)
        },
        Call(name: "log", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.log(.events, of: machine.name, limit: 10)
        },
        Call(name: "events", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.events(after: nil, of: machine.name, waiting: .zero)
        },
        Call(name: "perform", asked: .grant(.input), leases: true) { gate, machine in
            try await gate.perform([.press(Keystroke(.a))], on: machine.id)
        },
        Call(name: "resize", asked: .grant(.input), leases: true) { gate, machine in
            _ = try await gate.resizeDisplay(of: machine.name, width: 1024, height: 768, scale: nil)
        },
        Call(name: "sign in", asked: .grant(.input), leases: true) { gate, machine in
            _ = try await gate.signIn(machine.name, assumingLocked: false)
        },
        Call(name: "run", asked: .grant(.execAdmin), leases: true) { gate, machine in
            _ = try await gate.guest(.startProcess(Self.process, id: "0123456789abcdef", again: false), in: machine.id)
        },
        Call(name: "read", asked: .grant(.guestFiles), leases: false) { gate, machine in
            _ = try await gate.guest(.readFile(path: "/etc/hosts", offset: 0, length: 10), in: machine.id)
        },
        Call(name: "write", asked: .grant(.guestFiles), leases: true) { gate, machine in
            _ = try await gate.guest(
                .writeFile(GuestFileWrite(path: "/tmp/a", offset: 0, data: Data(), truncates: true)), in: machine.id)
        },
        Call(name: "snapshot", asked: .grant(.snapshots), leases: true) { gate, machine in
            _ = try await gate.createSnapshot(of: machine.name, named: nil, includingMemory: false)
        },
        Call(name: "revert", asked: .grant(.snapshots), leases: true) { gate, machine in
            _ = try await gate.revert(machine.name, to: "x")
        },
        Call(name: "delete snapshot", asked: .grant(.snapshots), leases: true) { gate, machine in
            try await gate.deleteSnapshot("x", of: machine.name)
        },
        Call(name: "start", asked: .grant(.lifecycle), leases: true) { gate, machine in
            _ = try await gate.startMachine(named: machine.name)
        },
        Call(name: "stop", asked: .grant(.lifecycle), leases: true) { gate, machine in
            try await gate.stop(machine.id, force: false)
        },
        Call(name: "delete", asked: .grant(.lifecycle), leases: nil) { gate, machine in
            try await gate.deleteMachine(named: machine.name)
        },
        Call(name: "grow disk", asked: .grant(.lifecycle), leases: true) { gate, machine in
            _ = try await gate.startJob(.growDisk(machine: machine.name, size: 16 << 30), media: nil)
        },
        Call(name: "clone", asked: .grant(.lifecycle), leases: false) { gate, machine in
            _ = try await gate.cloneMachine(CloneRequest(source: machine.name, name: "copy"))
        },
        Call(name: "create", asked: .newMachines, leases: nil) { gate, _ in
            _ = try await gate.startJob(
                .createMachine(
                    MachineRequest(
                        name: "new", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)),
                media: nil)
        },
        // The Mac fetches what an agent names (ADR-0090).
        Call(name: "offered checksum", asked: .newMachines, leases: nil) { gate, _ in
            _ = try await gate.offeredChecksum(for: URL(string: "https://dl.example/os.qcow2")!)
        },
        Call(name: "estimate by URL", asked: .newMachines, leases: nil) { gate, _ in
            _ = try await gate.storageEstimate(
                template: MachineTemplate.linuxImage.id, diskSize: 32 << 30, file: nil,
                imageURL: URL(string: "https://dl.example/os.qcow2")!, image: nil, volume: nil)
        },
        Call(name: "throwaway run", asked: .grant(.execAdmin), leases: false) { gate, machine in
            _ = try await gate.startJob(.run(RunRequest(source: machine.name, process: Self.process)), media: nil)
        },
        Call(name: "exec job", asked: .grant(.execAdmin), leases: true) { gate, machine in
            _ = try await gate.startJob(.execute(machine: machine.name, process: Self.process, input: nil), media: nil)
        },
        Call(name: "list forwards", asked: .grant(.observe), leases: false) { gate, machine in
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [])
        },
        // An agent narrows a machine's network access with scope network and the lease (ADR-0086).
        Call(name: "narrow egress", asked: .grant(.network), leases: true) { gate, machine in
            _ = try await gate.change(.egress(.mode(.blocked)), of: machine.name)
        },
        Call(name: "remove a forward", asked: .grant(.network), leases: true) { gate, machine in
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [PortForward.Key(hostPort: 8080)])
        },
        Call(name: "push", asked: .copy(.toGuest), leases: true) { gate, machine in
            _ = try await gate.startJob(
                .transfer(
                    FileTransfer(
                        machine: machine.name, direction: .push,
                        paths: FileCopy(host: "/Users/dat/Downloads/a.txt", guest: "/tmp/a.txt"))),
                media: nil)
        },
        Call(name: "workspace push", asked: .copy(.toGuest), leases: true) { gate, machine in
            _ = try await gate.startJob(
                .workspacePush(
                    machine: machine.name, request: WorkspaceRequest(folder: "/Users/dat/Documents/app"),
                    replace: false),
                media: nil)
        },
        // The machine is stopped, so the diff starts and stops it.
        Call(name: "workspace diff", asked: .copy(.toMac), leases: true) { gate, machine in
            _ = try await gate.startJob(
                .workspaceDiff(machine: machine.name, output: "/Users/dat/Downloads/app.patch"), media: nil)
        },
        Call(name: "pull", asked: .copy(.toMac), leases: false) { gate, machine in
            _ = try await gate.startJob(
                .transfer(
                    FileTransfer(
                        machine: machine.name, direction: .pull,
                        paths: FileCopy(host: "/Users/dat/Downloads/a.txt", guest: "/tmp/a.txt"))),
                media: nil)
        },
    ]

    // Allows each question a call raises, as the person would for the session, until it asks no more; other errors,
    // such as a stopped machine's, come after the authorization this is about.
    func allowing(_ body: () async throws -> Void) async throws {
        for _ in 0..<4 {
            do {
                try await body()
                return
            } catch ServiceError.approvalPending(let ticket) {
                let question = try await world.question(ticket)
                let scopes: Set<AgentScope> = if case .grant(let grant) = question.subject { grant.needed } else { [] }
                let duration: GrantDuration? = if case .grant = question.subject { .session } else { nil }
                try await world.access.answer(ticket.id, with: .allow(duration: duration, scopes: scopes))
            } catch {
                return
            }
        }
        Issue.record("It still asks.")
    }

    @Test(arguments: calls.map(\.name)) func eachCallNeedsItsScopesAndTheLease(_ name: String) async throws {
        let call = try #require(Self.calls.first { $0.name == name })
        let machine = try await world.machine()
        let session = try await world.session()
        let gate = world.gate(session)

        let ticket = try await world.ticket { try await call.body(gate, machine) }

        switch (call.asked, try await world.question(ticket).subject) {
        case (.grant(let scope), .grant(let grant)):
            #expect(grant.needed == [scope] && grant.machineName == machine.name, "\(name)")
        case (.newMachines, .grant(let grant)):
            #expect(grant.target == .newMachines && grant.needed == [.lifecycle], "\(name)")
        case (.copy(let direction), .copy(let copy)):
            #expect(copy.direction == direction && copy.machineName == machine.name, "\(name)")
        case (_, let subject):
            Issue.record("\(name) asks to \(subject.summary).")
        }
        try await allowing { try await call.body(gate, machine) }
        if let leases = call.leases {
            let holder = try await world.supervisor.info(of: machine.name).control?.holder.session
            #expect((holder == session.id) == leases, "\(name)")
        }
    }

    // Save in the Agents window replaces the client's grants on the machine: what it no longer ticks asks again at the
    // next call (ADR-0107 point 4).
    @Test func aReplacedGrantStopsTheNextCall() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.observe, .input], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        _ = try await gate.screenshot(of: machine.id)
        try await gate.perform([.press(Keystroke(.a))], on: machine.id)

        _ = try await world.person.grant(
            GrantRequest(
                client: AgentWorld.claude.executable, target: .machine("dev"), scopes: [.observe], duration: .always,
                replacing: true))

        _ = try await gate.screenshot(of: machine.id)
        let ticket = try await world.ticket {
            try await gate.perform([.press(Keystroke(.b))], on: machine.id)
        }
        #expect(try await world.question(ticket).subject.target == .machine(machine.id))
    }

    // An agent's growth takes the lease, so its session's snapshot has the size before, which Undo gives back
    // (ADR-0088).
    @Test func undoGivesBackTheSizeBeforeAnAgentGrewTheDisk() async throws {
        let machine = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        let started = try await gate.startJob(.growDisk(machine: machine.name, size: 16 << 30), media: nil)
        let ended = try await gate.job(started.id, waiting: .seconds(30))

        #expect(ended.state == .succeeded, "\(ended)")
        #expect(try await world.library.machine(named: "dev").diskSize == 16 << 30)
        let taken = try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record)
            .filter { $0.session != nil }
        #expect(taken.map(\.hardware.diskSize) == [8 << 30] && taken.first?.partitionGrowth == nil)

        try await world.undoAgentSession(of: "dev")

        let undone = try await world.library.machine(named: "dev")
        #expect(undone.diskSize == 8 << 30 && undone.partitionGrowth == nil)
    }

    // Each snapshot keeps its own rule, and Undo Agent Session goes back to the session's (ADR-0094).
    @Test func anAgentsStartOnAnotherVersionSavesItsSessionThenTheUpdate() async throws {
        let world = AgentWorld(build: FakeInstalledApp.a)
        _ = try await world.machine()
        var machine = try await world.library.machine(named: "dev")
        machine.lastBuild = FakeInstalledApp.b
        try await world.store.update(machine)
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        _ = try await gate.startMachine(named: "dev", options: StartOptions())

        let taken = try await world.library.snapshots(of: machine)
        #expect(taken.map(\.origin.kind) == [.agentSession, .beforeUpdate], "\(taken.map(\.origin))")
        _ = try await world.supervisor.checkIn(machine.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: machine.id)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)
        try await world.undoAgentSession(of: "dev")
        #expect(await world.store.reverts.last?.snapshot == taken.first?.id)
    }

    // A workspace's copies are host transfers that an allowed folder covers, and are asked about otherwise (ADR-0082).
    @Test func anAllowedFolderCoversAWorkspace() async throws {
        let machine = try await world.machine()
        try await world.grant(
            [.hostTransfer, .lifecycle], on: .machine("dev"), folders: [FolderAllowance(path: "/Users/dat/Documents")])
        let gate = world.gate(try await world.session())
        do {
            _ = try await gate.startJob(
                .workspacePush(
                    machine: machine.name, request: WorkspaceRequest(folder: "/Users/dat/Documents/app"),
                    replace: false),
                media: nil)
        } catch ServiceError.approvalPending {
            Issue.record("The allowed folder covers the push.")
        } catch {}
        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .workspacePush(
                    machine: machine.name, request: WorkspaceRequest(folder: "/Users/dat/Downloads/app"),
                    replace: false),
                media: nil)
        }
        guard case .copy(let copy) = try await world.question(ticket).subject else {
            Issue.record("A folder outside is asked about.")
            return
        }
        #expect(copy.direction == .toGuest && copy.hostPath == "/Users/dat/Downloads/app")
    }

    // ADR-0147 point 8: an export writes a file of the Mac's, whose path comes from the descriptor, asked each time.
    @Test func anExportAsksAboutItsFile() async throws {
        let machine = try await world.machine()
        world.files.hand("dev.qcow2", from: "/Users/dat/Exports/dev.qcow2")
        try await world.grant([.hostTransfer, .lifecycle], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        let file = HandedSource(HandedFile(handle: FileHandle.nullDevice, name: "dev.qcow2"))

        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .exportDisk(DiskExportRequest(machine: machine.name, format: .qcow2)), media: file)
        }
        guard case .copy(let copy) = try await world.question(ticket).subject else {
            Issue.record("The file is asked about.")
            return
        }
        #expect(copy.direction == .toMac && copy.hostPath == "/Users/dat/Exports/dev.qcow2")
        #expect(copy.guestPath == "disk 1" && copy.machineName == "dev")
    }

    // ADR-0082 point 11: a workspace's diff comes out at an agent's stop, whatever its request says.
    @Test func anAgentsStopTakesTheDiff() async throws {
        var machine = try await world.machine()
        machine.isEphemeral = true
        machine.workspace = WorkspaceRecord(
            folder: "/Users/dat/app", guestPath: "/home/dat/app", isGitWorkTree: false, files: 1, bytes: 1)
        try await world.store.update(machine)
        try await world.run(machine)
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        _ = try await gate.stop(machine.id, force: false, workspace: .discard)

        #expect(try await world.library.machine(named: "dev").workspace != nil, "not let go as .discard would")
    }

    // A diff of a stopped machine starts and stops it, which the lifecycle scope covers (ADR-0082 point 13).
    @Test func anAgentsDiffOfAStoppedMachineNeedsTheLifecycle() async throws {
        let machine = try await world.machine()
        try await world.grant(
            [.hostTransfer], on: .machine("dev"), for: .always, folders: [FolderAllowance(path: "/Users/dat/Downloads")]
        )
        let gate = world.gate(try await world.session())
        let diff = JobRequest.workspaceDiff(machine: machine.name, output: "/Users/dat/Downloads/a.patch")

        let ticket = try await world.ticket { _ = try await gate.startJob(diff, media: nil) }
        guard case .grant(let grant) = try await world.question(ticket).subject else {
            Issue.record("Starting the machine is asked about.")
            return
        }
        #expect(grant.needed == [.lifecycle])
        try await world.run(machine)
        _ = try await gate.startJob(diff, media: nil)
    }

    // Taking the lease on purpose needs a scope that changes the machine.
    @Test func acquiringTheLeaseNeedsAChangingScope() async throws {
        let machine = try await world.machine()
        let gate = world.gate(try await world.session())

        for scopes: Set<AgentScope> in [[], [.observe]] {
            if !scopes.isEmpty {
                try await world.grant(scopes, on: .machine("dev"))
            }
            await #expect(
                throws: ServiceError.notPermitted(PermissionDenial(operation: "dev", reason: .nothingToControl))
            ) {
                _ = try await gate.acquireControl(of: machine.name, minutes: nil, waiting: .zero)
            }
        }
        try await world.grant([.input], on: .machine("dev"))
        #expect(try await gate.acquireControl(of: machine.name, minutes: 5, waiting: .zero).length == 5)
    }

    // Installation media handed to a creation is a file of the Mac's, asked about each time.
    @Test func handedMediaIsAskedAbout() async throws {
        world.files.hand("win.iso", from: "/Users/dat/Downloads/win.iso")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        let creation = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)

        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .createMachine(creation), media: HandedFile(handle: FileHandle.nullDevice, name: "win.iso"))
        }

        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/Downloads/win.iso", purpose: "installs win"))
    }

    // A disk image by path is a file of the Mac's, asked about each time; one by URL, and user-data, ask nothing beyond
    // creating machines (ADR-0090).
    @Test func aDiskImagesPathIsAskedAboutAndItsURLIsNot() async throws {
        world.files.hand("alpine.qcow2", from: "/Users/dat/Downloads/alpine.qcow2")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        var byPath = MachineRequest(template: .linuxImage, name: "alpine")
        byPath.installationFileName = "alpine.qcow2"
        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .createMachine(byPath), media: HandedFile(handle: FileHandle.nullDevice, name: "alpine.qcow2"))
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/Downloads/alpine.qcow2", purpose: "becomes the disk of alpine"))

        var byURL = MachineRequest(template: .linuxImage, name: "web")
        byURL.imageURL = URL(string: "https://dl.example/os.qcow2")
        byURL.checksum = .digest(FileDigest(algorithm: .sha256, hex: String(repeating: "a", count: 64)))
        byURL.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        _ = try await gate.startJob(.createMachine(byURL), media: nil)
    }

    // Another app's machine is its folder on the Mac, asked about each time; a handed file elsewhere refuses the job
    // (ADR-0117).
    @Test func anImportAsksAboutItsFolder() async throws {
        world.files.hand("Windows 11.vmx", from: "/Users/dat/VMs/Windows 11/Windows 11.vmx")
        world.files.hand("Windows 11.vmdk", from: "/Users/dat/VMs/Windows 11/Windows 11.vmdk")
        world.files.hand("other.vmdk", from: "/Users/dat/Elsewhere/other.vmdk")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        var request = MachineRequest(template: .windowsImport, name: "win")
        request.importIdentity = .keep
        func source(_ names: [String]) -> HandedSource {
            HandedSource(
                folder: "/tmp/not-taken", chosen: nil, entries: names,
                files: names.map { HandedFile(handle: FileHandle.nullDevice, name: $0) })
        }

        let ticket = try await world.ticket {
            _ = try await gate.startJob(.createMachine(request), media: source(["Windows 11.vmx", "Windows 11.vmdk"]))
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/VMs/Windows 11", purpose: "is imported as win"))

        await #expect(throws: ServiceError.invalidInput("The handed files do not lie in one folder.")) {
            _ = try await gate.startJob(.createMachine(request), media: source(["Windows 11.vmx", "other.vmdk"]))
        }
    }

    // An import without a name, and a resume, say what the file is for without a name they do not have yet.
    func importSource() -> HandedSource {
        HandedSource(
            folder: "/Users/dat/VMs/Windows 11", chosen: "Windows 11.vmdk", entries: ["Windows 11.vmdk"],
            files: [HandedFile(handle: FileHandle.nullDevice, name: "Windows 11.vmdk")])
    }

    @Test func anUnnamedImportAsksInAWholeSentence() async throws {
        world.files.hand("Windows 11.vmdk", from: "/Users/dat/VMs/Windows 11/Windows 11.vmdk")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        var request = MachineRequest(template: .windowsImport, name: "")
        request.importIdentity = .keep
        let ticket = try await world.ticket {
            _ = try await gate.startJob(.createMachine(request), media: importSource())
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/VMs/Windows 11/Windows 11.vmdk", purpose: "is imported as a new machine")
        )
    }

    @Test func aResumeSaysItResumesTheCreation() async throws {
        world.files.hand("Windows 11.vmdk", from: "/Users/dat/VMs/Windows 11/Windows 11.vmdk")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        let ticket = try await world.ticket {
            _ = try await gate.startJob(.resumeCreation("windows-11"), media: importSource())
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(
                    path: "/Users/dat/VMs/Windows 11/Windows 11.vmdk", purpose: "resumes the creation of windows-11"))
    }

    // An ISO named through a link is the file it leads to, which the person approves (ADR-0047).
    @Test func anISOThroughALinkAsksAboutItsFile() async throws {
        world.files.hand("win.iso", from: "/Users/dat/Downloads/Win11_25H2_English_Arm64.iso")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        let creation = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let ticket = try await world.ticket {
            _ = try await gate.startJob(
                .createMachine(creation), media: HandedFile(handle: FileHandle.nullDevice, name: "win.iso"))
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/Downloads/Win11_25H2_English_Arm64.iso", purpose: "installs win"))
    }

    @Test func theSurveyAsksAsTheImportDoesAndTheDiscIsThePersons() async throws {
        world.files.hand("disk.vmdk", from: "/Users/dat/VMs/disk.vmdk")
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        let ticket = try await world.ticket {
            _ = try await gate.surveyImport(HandedSource(HandedFile(handle: FileHandle.nullDevice, name: "disk.vmdk")))
        }
        #expect(
            try await world.question(ticket).subject
                == .hostFile(path: "/Users/dat/VMs/disk.vmdk", purpose: "is read to import a machine"))
        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "Saving the preparation disc", reason: .personOnly))
        ) {
            try await gate.writePreparationDisc(into: FileHandle.nullDevice)
        }
    }

    // An estimate without a URL reads only the volume.
    @Test func estimatesWithoutAURLAskNothing() async throws {
        let gate = world.gate(try await world.session())
        _ = try await gate.storageEstimate(
            template: "debian-13", diskSize: 8 << 30, file: nil, imageURL: nil, image: nil, volume: nil)
    }

    // A run without the virtio GPU and a driver install are the person's, from the command line, as a call or a job
    // (ADR-0114).
    @Test func refusesTheBasicDisplayAndTheDriversToAnAgent() async throws {
        _ = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        for options in [StartOptions(basicDisplay: true), StartOptions(installsDrivers: true)] {
            for asJob in [false, true] {
                do {
                    if asJob {
                        _ = try await gate.startJob(
                            .startMachine(name: "dev", readiness: .running, options: options), media: nil)
                    } else {
                        _ = try await gate.startMachine(named: "dev", options: options)
                    }
                    Issue.record("The agent started dev with \(options).")
                } catch ServiceError.notPermitted(let denial) {
                    #expect(denial.reason == .personOnly, "\(denial)")
                }
            }
        }
        #expect(world.launcher.launched.isEmpty)
    }

    // Backups are the person's setting (ADR-0124 point 7).
    @Test func refusesChangingBackups() async throws {
        let gate = world.gate(try await world.session())

        do {
            try await gate.setMachineBackups(included: true)
            Issue.record("The agent changed backups.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly && denial.operation == "Changing backups")
        }
        #expect(try await world.supervisor.status().backsUpMachines == false)
    }

    // A template is the person's to make and turn back; an agent with lifecycle clones it (ADR-0161).
    @Test func refusesMakingTemplatesAndClonesThem() async throws {
        _ = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())

        for (operation, makes) in [("Making a template", true), ("Turning a template back into a machine", false)] {
            do {
                _ = try await makes ? gate.makeTemplate(of: "dev") : gate.removeTemplate(of: "dev")
                Issue.record("The agent did: \(operation).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly && denial.operation == operation)
            }
        }
        #expect(try await world.supervisor.library().templates.isEmpty)

        _ = try await world.supervisor.makeTemplate(of: "dev")
        let clone = try await gate.cloneMachine(CloneRequest(source: "dev", name: "web"))
        #expect(clone.origin?.templateSince != nil && !clone.isTemplate)
    }

    // An agent never widens its own client's profile (ADR-0143 point 8).
    @Test func refusesSettingAProfile() async throws {
        let session = try await world.session()
        _ = try await world.person.setClientProfile(ClientProfileRequest(client: "claude-code", profile: .readOnly))

        do {
            _ = try await world.gate(session).setClientProfile(
                ClientProfileRequest(client: "claude-code", profile: .full))
            Issue.record("The agent set a profile.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly && denial.operation == "Setting an agent's profile")
        }
        #expect(world.permissions.book?.clients.map(\.profile) == [.readOnly])
    }

    // The snapshot a session began with is the person's way back, whatever the agent names it by.
    @Test func aSessionsSnapshotIsNotTheAgentsToDelete() async throws {
        let machine = try await world.machine()
        try await world.grant([.snapshots], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        _ = try await gate.createSnapshot(of: machine.name, named: "mine", includingMemory: false)
        let began = try #require(
            try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).map(\.record).first {
                $0.session != nil
            })
        _ = try await gate.createSnapshot(of: machine.name, named: began.id.uuidString, includingMemory: false)

        for reference in [began.name, began.id.uuidString] {
            do {
                try await gate.deleteSnapshot(reference, of: machine.name)
                Issue.record("The agent deleted its session's snapshot by \(reference).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
        try await gate.deleteSnapshot("mine", of: machine.name)
        #expect(
            try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).contains {
                $0.id == began.id
            })
    }

    @Test func aReadOnlySessionIsRefusedBelowTheMCPFilter() async throws {
        let machine = try await world.machine()
        try await world.grant([.observe, .execAdmin], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session(profile: .readOnly))

        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "running programs in dev", reason: .profile(.readOnly)))
        ) {
            _ = try await gate.guest(
                .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), in: machine.id)
        }
    }

    @Test func specFilesPasswordsSettingsAndSharesAreRefused() async throws {
        let machine = try await world.machine()
        try await world.grant(Set(AgentScope.allCases), on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        let refusals: [@Sendable () async throws -> Void] = [
            { _ = try await gate.start(Fixtures.spec()) },
            { try await gate.setPassword("x", of: machine.name) },
            { _ = try await gate.change(.clipboard(.both), of: machine.name) },
            {
                _ = try await gate.change(
                    .share(SharedFolder(name: "home", folder: URL(filePath: "/Users/dat"))), of: machine.name)
            },
            { _ = try await gate.sshEndpoint(of: machine.name, user: nil, renewHostKey: false) },
            { _ = try await gate.openGuestStream(of: machine.name, port: 22) },
            { _ = try await gate.change(.forward(PortForward(hostPort: 8080, guestPort: 80)), of: machine.name) },
            { _ = try await gate.change(.unforward(PortForward.Key(hostPort: 8080)), of: machine.name) },
            { _ = try await gate.change(.keepsMacAwake(true), of: machine.name) },
            { _ = try await gate.control(.resume, of: machine.name) },
            { _ = try await gate.undoAgentSession(of: machine.name, expecting: UUID()) },
            { _ = try await gate.editSnapshot("x", of: machine.name, SnapshotEdit(isKept: true)) },
            { try await gate.pause(machine.id) },
            { _ = try await gate.startJob(.compactDisk(machine: machine.name), media: nil) },
            {
                _ = try await gate.grant(
                    GrantRequest(client: "x", target: .newMachines, scopes: [.lifecycle], duration: .day))
            },
            { try await gate.answer(ApprovalID(), with: .allow(duration: .always)) },
            { _ = try await gate.remountShares(of: machine.name) },
        ]
        for refusal in refusals {
            do {
                try await refusal()
                Issue.record("An agent's session did something the person's alone.")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
    }

    // Rosetta is the person's setting, which an agent's session never turns on (ADR-0134).
    @Test func agentsCannotTurnOnRosetta() async throws {
        let machine = try await world.machine()
        try await world.grant(Set(AgentScope.allCases), on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        do {
            _ = try await gate.change(.rosetta(true), of: machine.name)
            Issue.record("An agent's session turned Rosetta on.")
        } catch ServiceError.notPermitted(let denial) {
            #expect(denial.reason == .personOnly)
        }
        #expect(try await world.library.machine(named: machine.name).rosetta == nil)
    }

    // A disc is the person's: no tool and no session changes it (ADR-0152).
    @Test func refusesDiscChanges() async throws {
        let machine = try await world.machine()
        try await world.grant(Set(AgentScope.allCases), on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        for change: DiscChange in [
            .insert(URL(filePath: "/Users/dat/osmdisc1.iso"), drive: 1, force: false), .eject(drive: 1, force: true),
        ] {
            do {
                _ = try await gate.change(.disc(change), of: machine.name)
                Issue.record("An agent's session changed a disc.")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly)
            }
        }
        #expect(try await world.library.machine(named: machine.name).disc == nil)
    }

    // Widening is the person's, whatever the session holds (ADR-0086 decision 13).
    @Test func aWideningIsPersonOnly() async throws {
        let machine = try await world.machine()
        try await world.grant([.network], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        _ = try await gate.change(.egress(.mode(.blocked)), of: machine.name)
        for edit in [EgressEdit.mode(.open), .allow([try EgressRule("example.com")])] {
            await #expect {
                _ = try await gate.change(.egress(edit), of: machine.name)
            } throws: { error in
                guard case ServiceError.notPermitted(let denial) = error else { return false }
                return denial.reason == .personOnly
            }
        }
        #expect(try await world.library.machine(named: machine.name).egress == .blocked)
    }

    @Test func noOtherSettingReachesAnAgent() async throws {
        let machine = try await world.machine()
        try await world.grant([.network, .lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        await #expect(throws: ServiceError.self) { _ = try await gate.change(.clipboard(.both), of: machine.name) }
    }

    @Test func restartIsPersonOnly() async throws {
        let machine = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        await #expect {
            _ = try await gate.restartMachine(named: machine.name)
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
    }

    // As a job and at once, as vm_clone asks: a blocked source with rules gives no open clone, nor an allowlist one
    // that would let its rules out; a clone as narrow passes.
    @Test func aCloneIsNeverWiderThanItsSource() async throws {
        let machine = try await world.machine()
        let rules = [try EgressRule("example.com")]
        _ = try await world.supervisor.change(
            .egress(.replace(EgressPolicy(mode: .blocked, rules: rules))), of: machine.name)
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let personOnly: @Sendable (any Error) -> Bool = { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        await #expect {
            _ = try await gate.startJob(
                .cloneMachine(CloneRequest(source: machine.name, name: "wide", egress: .open)), media: nil)
        } throws: { personOnly($0) }
        for wider in [EgressPolicy.open, EgressPolicy(mode: .allowlist, rules: rules)] {
            await #expect {
                _ = try await gate.cloneMachine(CloneRequest(source: machine.name, name: "wide", egress: wider))
            } throws: { personOnly($0) }
        }
        let narrow = try await gate.cloneMachine(
            CloneRequest(source: machine.name, name: "narrow", egress: EgressPolicy(mode: .blocked, rules: rules)))
        #expect(narrow.egressPolicy.mode == .blocked)
    }

    // An agent's sandbox of an open machine may be blocked but gets no rule beyond the preset's, as a job or at once
    // (ADR-0082 point 12).
    @Test func anAgentsSandboxIsNeverWiderThanThePresetGivesIt() async throws {
        let machine = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"), for: .always)
        try await world.grant([.lifecycle], on: .newMachines, for: .always)
        let gate = world.gate(try await world.session())
        let personOnly: @Sendable (any Error) -> Bool = { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .personOnly
        }
        let mac = EgressPolicy(mode: .allowlist, rules: [try EgressRule("tcp host:22")])
        await #expect {
            _ = try await gate.startJob(
                .cloneMachine(CloneRequest(source: machine.name, name: "wide", preset: .agentSandbox, egress: mac)),
                media: nil)
        } throws: { personOnly($0) }
        await #expect {
            _ = try await gate.cloneMachine(
                CloneRequest(source: machine.name, name: "wide", preset: .agentSandbox, egress: mac))
        } throws: { personOnly($0) }
        let sandbox = try await gate.cloneMachine(
            CloneRequest(source: machine.name, name: "sandbox", preset: .agentSandbox))
        #expect(sandbox.egressPolicy == MachinePreset.agentSandbox.egress(from: .open).policy)
        let blocked = try await gate.cloneMachine(
            CloneRequest(
                source: machine.name, name: "blocked", preset: .agentSandbox,
                egress: EgressPolicy(mode: .blocked, rules: sandbox.egressPolicy.rules)))
        #expect(blocked.egressPolicy.mode == .blocked)
    }

    // A forward puts code the guest controls on a localhost port of the Mac: the person answers each request that adds
    // one, whatever the session holds (ADR-0084).
    @Test func anAdditionNeedsNetworkAndAsksEachTime() async throws {
        let machine = try await world.machine()
        try await world.grant([.network], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        let web = PortForward(hostPort: 8080, guestPort: 80)

        for forward in [web, PortForward(hostPort: 8081, guestPort: 81)] {
            let ticket = try await world.ticket {
                _ = try await gate.changeForwards(of: machine.name, adding: [forward], removing: [])
            }
            let question = try await world.question(ticket)
            #expect(
                question.subject
                    == .forward(ForwardQuestion(machine: machine.id, machineName: "dev", forwards: [forward])))
            #expect(question.durations.isEmpty, "for this request only")
            try await world.access.answer(ticket.id, with: .allow(duration: nil))
            _ = try await gate.changeForwards(of: machine.name, adding: [forward], removing: [])
        }
        #expect(try await world.supervisor.info(of: "dev").configuration?.forwards?.count == 2)
        // Removing asks nothing more of a session with scope network.
        _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [web.key])

        let refused = PortForward(hostPort: 9000, guestPort: 9000)
        let ticket = try await world.ticket {
            _ = try await gate.changeForwards(of: machine.name, adding: [refused], removing: [])
        }
        try await world.access.answer(ticket.id, with: .deny)
        await #expect(throws: ServiceError.self) {
            _ = try await gate.changeForwards(of: machine.name, adding: [refused], removing: [])
        }
        #expect(try await world.supervisor.info(of: "dev").configuration?.forwards?.map(\.hostPort) == [8081])
    }

    @Test func aReadOnlySessionCannotForward() async throws {
        let machine = try await world.machine()
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session(profile: .readOnly))

        #expect(try await gate.changeForwards(of: machine.name, adding: [], removing: []).isEmpty)
        await #expect {
            _ = try await gate.changeForwards(of: machine.name, adding: [], removing: [PortForward.Key(hostPort: 8080)])
        } throws: { error in
            guard case ServiceError.notPermitted(let denial) = error else { return false }
            return denial.reason == .profile(.readOnly)
        }
    }

    @Test func followsOnlyItsOwnProcesses() async throws {
        let machine = try await world.machine()
        try await world.grant([.execAdmin], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.notThisSessionsProcess("abcd")) {
            _ = try await gate.guest(
                .readOutput(process: "abcd", stream: .standardOutput, offset: 0, length: 10, wait: .zero),
                in: machine.id)
        }
        // Another session's id, sent as a start sent again, would answer for its program.
        try await world.run(machine)
        let other = world.gate(try await world.session(600))
        let id = "0123456789abcdef"
        _ = try await other.guest(
            .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: false), in: machine.id)
        await #expect(throws: ServiceError.notThisSessionsProcess(id)) {
            _ = try await gate.guest(
                .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: true), in: machine.id)
        }
        _ = try await other.guest(
            .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: true), in: machine.id)
    }

    func read(_ gate: some VirtualMachineService, _ request: AccessibilityReadRequest, on machine: VirtualMachineID)
        async throws -> AccessibilityRead
    {
        guard case .accessibilityTree(let read) = try await gate.guest(.accessibilityTree(request), in: machine) else {
            throw TestFailure(description: "no read")
        }
        return read
    }

    // Another session's read holds the screen as it was, perhaps before this session's grant (ADR-0142).
    @Test func aSessionComparesOnlyWithItsOwnReads() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        let gate = world.gate(try await world.session())
        let other = world.gate(try await world.session(600))
        let first = try await read(gate, .tree(AccessibilityTreeRequest(), mode: .full), on: machine.id)
        let asked = world.control.guest.treeRequests.count

        await #expect(throws: ServiceError.noSuchElementRead(first.id)) {
            try await read(other, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        }
        #expect(world.control.guest.treeRequests.count == asked, "the worker is not asked")

        let own = try await read(gate, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        #expect(own.changes?.since == first.id)
        let persons = try await read(
            world.supervisor, .changes(since: own.id, timeout: .seconds(5)), on: machine.id)
        #expect(persons.changes?.since == own.id, "the person's command line names any kept read")
        await #expect(throws: ServiceError.noSuchElementRead(persons.id)) {
            try await read(gate, .changes(since: persons.id, timeout: .seconds(5)), on: machine.id)
        }
    }

    @Test func listsJobsOfObservedMachinesAndCancelsOnlyItsOwn() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let job = try await world.queue.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["sleep", "5"]), input: nil))
        let gate = world.gate(try await world.session())

        #expect(try await gate.jobs().isEmpty)
        await #expect(throws: ServiceError.noSuchJob(job.id.description)) { try await gate.job(job.id, waiting: .zero) }
        await #expect(throws: ServiceError.notThisSessionsJob(job.id.description)) { try await gate.cancelJob(job.id) }

        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await gate.jobs().map(\.id) == [job.id])
        try? await world.queue.cancelJob(job.id)
    }

    @Test func filtersEventsAndJobs() async throws {
        let seen = try await world.machine("seen")
        let hidden = try await world.machine("hidden")
        try await world.run(seen, worker: 7)
        try await world.run(hidden, worker: 8)
        var jobs: [JobID] = []
        for name in ["seen", "hidden"] {
            let job = try await world.queue.startJob(
                .execute(machine: name, process: GuestProcessRequest(["sleep", "5"]), input: nil))
            jobs.append(job.id)
        }
        try await world.grant([.observe], on: .machine("seen"))
        let gate = world.gate(try await world.session())

        let events = try await gate.events(after: nil, of: nil, waiting: .zero)

        #expect(!events.isEmpty && events.allSatisfy { $0.name == "seen" })
        #expect(try await gate.jobs().map(\.machine) == ["seen"])
        await #expect(throws: ServiceError.noSuchJob(jobs[1].description)) {
            try await gate.job(jobs[1], waiting: .zero)
        }
        for job in jobs {
            try? await world.queue.cancelJob(job)
        }
    }

    @Test func takesTheLeaseBeforeAChange() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.input], on: .machine("dev"))
        let session = try await world.session()

        try await world.gate(session).perform([.press(Keystroke(.a))], on: machine.id)

        let info = try await world.supervisor.info(of: "dev")
        #expect(info.control?.holder.session == session.id)
        #expect(world.control.inputOrigins == [.agent])
        #expect(world.control.begunControls.first?.lease.holder.session == session.id)
    }

    @Test func aHeldMachineNamesItsHolder() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.input, .lifecycle], on: .machine("dev"))
        try await world.grant(
            [.input, .lifecycle], on: .machine("dev"), to: AgentWorld.codex.executable)
        let first = try await world.session()
        try await world.gate(first).perform([.press(Keystroke(.a))], on: machine.id)
        let second = world.gate(try await world.session(501, client: AgentWorld.codex, clientProcess: 301))

        do {
            try await second.perform([.press(Keystroke(.b))], on: machine.id)
            Issue.record("The second session's change goes through.")
        } catch ServiceError.controlHeld(let holder, _) {
            #expect(holder == "“claude-code” by Anthropic PBC")
        }
        let deletion = try await world.ticket { try await second.deleteMachine(named: "dev") }
        try await world.access.answer(deletion.id, with: .allow(duration: nil))
        do {
            try await second.deleteMachine(named: "dev")
            Issue.record("The second session deletes the machine.")
        } catch ServiceError.controlHeld(let holder, _) {
            #expect(holder == "“claude-code” by Anthropic PBC")
        }
    }

    // An agent's clone is its own, without the source's shares or clipboard.
    @Test func setsTheCreatorOnCreateAndClone() async throws {
        _ = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)
        let session = try await world.session()

        let clone = try await world.gate(session).cloneMachine(
            CloneRequest(
                source: "dev", name: "copy", clipboard: .both,
                shares: [SharedFolder(name: "home", folder: URL(filePath: "/Users/dat"))], creator: "someone else"))

        #expect(clone.creator == session.client.key)
        #expect(clone.shares.isEmpty && clone.clipboard == .off)
    }

    @Test func anAgentsCloneGetsNoShares() async throws {
        var machine = try await world.machine()
        machine.shares = [SharedFolder(name: "home", folder: URL(filePath: "/Users/dat"))]
        try await world.store.update(machine)
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy"))

        #expect(clone.shares.isEmpty)
    }

    @Test func anAgentsCloneOfARecordedMachineIsRecorded() async throws {
        var machine = try await world.machine()
        machine.recording = .on
        try await world.store.update(machine)
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy", recording: .off))

        #expect(clone.recording == .on)
    }

    @Test func aPendingQuestionCarriesItsTicket() async throws {
        let machine = try await world.machine()
        let gate = world.gate(try await world.session())

        let ticket = try await world.ticket { _ = try await gate.info(of: machine.name) }

        #expect(ticket.summary == "use dev (observe)")
        #expect(ApprovalID(url: ticket.url) == ticket.id)
        #expect(try await gate.waitForApproval(ticket.id, waiting: .zero) == .pending(ticket))
    }

    @Test func inputCarriesTheSessionAsOrigin() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.input], on: .machine("dev"))

        try await world.gate(try await world.session()).perform([.press(Keystroke(.a))], on: machine.id)
        try await world.supervisor.perform([.press(Keystroke(.b))], on: machine.id)

        #expect(world.control.inputOrigins == [.agent, .person])
    }
}

// What reaches a suspended machine's guest says how it resumes, and takes no lease nor a session's snapshot (ADR-0064).
extension AgentGateTests {
    @Test func anAgentsInputOnASuspendedMachineTakesNoLease() async throws {
        let machine = try await world.machine()
        try await world.grant([.input, .guestFiles], on: .machine("dev"))
        await world.store.suspend(
            machine.id, Suspension(savedAt: .now, hostBuild: nil, bytes: 2 << 30, flushed: true, networkPath: .direct))
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.machineSuspended("dev")) {
            try await gate.perform([.press(Keystroke(.a))], on: machine.id)
        }
        await #expect(throws: ServiceError.machineSuspended("dev")) {
            _ = try await gate.guest(.readFile(path: "/etc/hostname", offset: 0, length: 16), in: machine.id)
        }

        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).isEmpty)
        #expect(world.control.inputOrigins.isEmpty)
    }
}

// An engine machine's sound reaches an agent without the Mac's device names, and an agent's clone of one is muted
// whatever its request says (ADR-0099 points 11 and 13).
extension AgentGateTests {
    func windowsMachine(sound: SoundSettings) async throws -> MachineConfiguration {
        var machine = try await world.machine()
        machine.operatingSystem = .windows
        machine.processor = ProcessorModel.standard(for: machine.engine)
        machine.memorySize = 4 << 30
        machine.sound = sound
        try await world.store.update(machine)
        return machine
    }

    @Test func anAgentLearnsNoMacSoundDevice() async throws {
        let machine = try await windowsMachine(sound: .standard)
        try await world.run(machine)
        world.control.soundDevices = ("MacBook Pro Speakers", "MacBook Pro Microphone")
        try await world.grant([.observe], on: .machine("dev"))
        #expect(try await world.supervisor.info(of: "dev").sound?.input?.device == "MacBook Pro Microphone")

        let info = try await world.gate(try await world.session()).info(of: "dev")

        let sound = try #require(info.sound)
        #expect(sound.output?.frames == 48_000 && sound.input?.frames == 48_000)
        #expect(sound.output?.device == nil && sound.input?.device == nil)
    }

    @Test func anAgentsCloneIsMuted() async throws {
        _ = try await windowsMachine(sound: .standard)
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)

        let clone = try await world.gate(try await world.session()).cloneMachine(
            CloneRequest(source: "dev", name: "copy", muted: false))

        #expect(clone.sound == .quiet)
    }
}

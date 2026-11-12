import Foundation
import OSMatesDomain
import Testing

@Suite struct AgentOperationTests {
    let dev = MachineFacts(
        id: VirtualMachineID(), name: "dev", account: "Dat", accountIsAdministrator: true, snapshotCount: 2)
    let spec = MachineFacts(id: VirtualMachineID(), name: "lab", isInLibrary: false)
    let diffs = "/Users/dat/Library/Application Support/OSMates/Workspaces"

    func process(_ user: String? = nil, desktop: Bool = false) -> GuestProcessRequest {
        GuestProcessRequest(["whoami"], user: user, runsOnDesktop: desktop)
    }

    @Test func classifiesEveryGuestRequest() {
        let cases: [(GuestRequest, AgentOperation.Kind, Set<AgentScope>, Bool)] = [
            (.startProcess(process(), id: "0123456789abcdef", again: false), .execute, [.execAdmin], true),
            (.startProcess(process("root"), id: "0123456789abcdef", again: false), .execute, [.execAdmin], true),
            (.startProcess(process("root"), id: "0123456789abcdef", again: true), .execute, [], false),
            (.writeInput(process: "ab", data: Data(), offset: 0, closing: true, wait: .zero), .execute, [], false),
            (
                .readOutput(process: "ab", stream: .standardOutput, offset: 0, length: 1, wait: .zero), .execute, [],
                false
            ),
            (.readFile(path: "/etc/hosts", offset: 0, length: 1), .readFiles, [.guestFiles], false),
            (.fileStatus(path: "/etc"), .readFiles, [.guestFiles], false),
            (
                .writeFile(GuestFileWrite(path: "/tmp/a", offset: 0, data: Data(), truncates: true)), .writeFiles,
                [.guestFiles], true
            ),
            (.waitForProcess(process: "ab", wait: .zero), .execute, [], false),
            (.signalProcess(process: "ab", signal: .terminate), .execute, [], false),
            (.releaseProcess(process: "ab"), .execute, [], false),
            (.fileDigest(path: "/etc/hosts"), .readFiles, [.guestFiles], false),
            (.info, .observe, [.observe], false),
            (.sessionState, .observe, [.observe], false),
            (.loginFocus(wait: .seconds(3)), .observe, [.observe], false),
            (.clipboardState, .observe, [.observe], false),
            (.readClipboard(part: .text, sequence: 1, offset: 0, length: 10), .observe, [.observe], false),
            (.accessibilityTree(.tree(AccessibilityTreeRequest(), mode: .full)), .observe, [.observe], false),
            (.accessibilityTree(.changes(since: "3f9a0c21", timeout: .seconds(5))), .observe, [.observe], false),
            (.stageClipboard(stage: 1, offset: 0, total: 1, data: Data([1])), .input, [.input], true),
            (.setClipboard(ClipboardSet(stage: 1)), .input, [.input], true),
            (.elementAction(ElementAction(ref: "kqzxw3", kind: .invoke)), .input, [.input], true),
        ]
        for (request, kind, scopes, control) in cases {
            let operation = AgentOperation.classify(request, on: dev)
            #expect(operation.kind == kind, "\(request)")
            #expect(operation.scopes == scopes, "\(request)")
            #expect(operation.needsControl == control, "\(request)")
            #expect(operation.target == .machine(dev.id))
        }
    }

    // The provisioned account by name, in any case, or the desktop of a machine whose account is one, runs as an
    // administrator; another named account does not.
    @Test func aSudoerIsAnAdministrator() {
        #expect(AgentOperation.execution(of: process("dat"), on: dev) == .execAdmin)
        #expect(AgentOperation.execution(of: process(desktop: true), on: dev) == .execAdmin)
        #expect(AgentOperation.execution(of: process("LocalSystem"), on: dev) == .execAdmin)
        #expect(AgentOperation.execution(of: process(), on: dev) == .execAdmin)
        #expect(AgentOperation.execution(of: process("guest"), on: dev) == .execUser)
        #expect(AgentOperation.execution(of: process("dat"), on: spec) == .execUser)
        #expect(AgentOperation.execution(of: process(desktop: true), on: spec) == .execUser)
    }

    // The host classifies the name it was sent: an alias such as macOS's "System Administrator" for root would pass as
    // another account, which is why the guest agent runs a program only as an account named by its short name.
    @Test func onlyTheShortNameIsClassified() {
        #expect(AgentOperation.execution(of: process("root"), on: dev) == .execAdmin)
        #expect(AgentOperation.execution(of: process("System Administrator"), on: dev) == .execUser)
    }

    @Test func classifiesEveryJobRequest() throws {
        let machines = ["dev": dev, "lab": spec]
        let lookUp: (String) throws -> MachineFacts = { name in
            guard let facts = machines[name] else { throw AgentOperationError.personOnly(name) }
            return facts
        }
        let create = try AgentOperation.classify(
            .createMachine(
                MachineRequest(name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)),
            by: "me", media: "/Users/dat/Downloads/win.iso", diffs: diffs, machine: lookUp)
        #expect(create.map(\.kind) == [.create, .create])
        #expect(create[1].question == .hostFile(path: "/Users/dat/Downloads/win.iso", purpose: "installs win"))

        let clone = try AgentOperation.classify(
            .cloneMachine(CloneRequest(source: "dev", name: "copy")), by: "me", media: nil, diffs: diffs,
            machine: lookUp)
        #expect(clone.map(\.target) == [.machine(dev.id), .newMachines])
        #expect(clone.allSatisfy { $0.scopes == [.lifecycle] && !$0.needsControl })

        let run = try AgentOperation.classify(
            .run(
                RunRequest(
                    source: "dev", process: process(), copiesIn: [FileCopy(host: "/tmp/in", guest: "/in")],
                    copiesOut: [FileCopy(host: "/tmp/out", guest: "/out")])),
            by: "me", media: nil, diffs: diffs, machine: lookUp)
        #expect(run.map(\.kind) == [.run, .run, .copy, .copy])
        #expect(run[0].scopes == [.execAdmin] && run[1].target == .newMachines)
        #expect(run.dropFirst(2).allSatisfy { $0.question != nil && !$0.needsControl })

        let push = try AgentOperation.classify(
            .transfer(FileTransfer(machine: "dev", direction: .push, paths: FileCopy(host: "/tmp/a", guest: "/a"))),
            by: "me", media: nil, diffs: diffs, machine: lookUp)
        #expect(push.first?.needsControl == true && push.first?.scopes == [.hostTransfer])
        let pull = try AgentOperation.classify(
            .transfer(FileTransfer(machine: "dev", direction: .pull, paths: FileCopy(host: "/tmp/a", guest: "/a"))),
            by: "me", media: nil, diffs: diffs, machine: lookUp)
        #expect(pull.first?.needsControl == false)
        guard case .copy(let question)? = pull.first?.question else {
            Issue.record("A pull asks.")
            return
        }
        #expect(question.direction == .toMac && question.hostPath == "/tmp/a" && question.guestPath == "/a")

        for job: JobRequest in [
            .snapshot(machine: "dev", name: nil, includingMemory: false), .revert(machine: "dev", snapshot: "s"),
            .startMachine(name: "dev", readiness: .running),
        ] {
            let operations = try AgentOperation.classify(job, by: "me", media: nil, diffs: diffs, machine: lookUp)
            #expect(operations.count == 1 && operations[0].needsControl, "\(job)")
        }
    }

    @Test func deletingNeedsTheLeaseAndAsksUnlessTheClientMadeIt() {
        let delete = AgentOperation.delete(dev, by: "me")
        #expect(delete.needsControl && delete.scopes == [.lifecycle])
        #expect(delete.question == .deleteMachine(machine: dev.id, name: "dev", snapshots: 2))
        var mine = dev
        mine.creator = "me"
        #expect(AgentOperation.delete(mine, by: "me").question == nil)
    }

    @Test func sharesNeedHostTransferForRunningTypingAndFiles() {
        var shared = dev
        shared.shares = [SharedFolder(name: "Projects", folder: URL(filePath: "/Users/dat/Projects"), readOnly: true)]
        #expect(
            shared.shares.map(FolderAllowance.init) == [FolderAllowance(path: "/Users/dat/Projects", readOnly: true)])
        for operation in [
            AgentOperation.input(shared), .execute(process(), on: shared), .readFiles(shared), .writeFiles(shared),
        ] {
            #expect(operation.reachesGuest)
        }
        for operation in [AgentOperation.observe(shared), .snapshot(shared), .stop(shared)] {
            #expect(!operation.reachesGuest)
        }
    }

    @Test func specFilesPasswordsSettingsAndSharesAreNeverAllowed() {
        #expect(throws: AgentOperationError.personOnly("Compacting a disk")) {
            try AgentOperation.classify(.compactDisk(machine: "dev"), by: "me", media: nil, diffs: diffs) { _ in dev }
        }
        // It installs with the account's password and restarts the guest; an agent runs softwareupdate itself
        // (ADR-0133).
        #expect(throws: AgentOperationError.personOnly("Updating macOS")) {
            try AgentOperation.classify(
                .updateMacOS(machine: "dev", label: nil, install: false), by: "me", media: nil, diffs: diffs
            ) { _ in dev }
        }
        // It suspends BitLocker in the guest, which puts the drive's key in the clear for a start (ADR-0172).
        for withoutAgent in [false, true] {
            #expect(throws: AgentOperationError.personOnly("Updating a machine's firmware")) {
                try AgentOperation.classify(
                    .updateFirmware(machine: "dev", withoutAgent: withoutAgent), by: "me", media: nil, diffs: diffs
                ) { _ in dev }
            }
        }
        // A move takes the machine off for as long as its copy runs, onto a volume the person chose (ADR-0159).
        #expect(throws: AgentOperationError.personOnly("Moving a machine to another volume")) {
            try AgentOperation.classify(
                .moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")), by: "me", media: nil,
                diffs: diffs
            ) { _ in dev }
        }
        // The images later machines start from stay where the person put them (ADR-0068).
        #expect(throws: AgentOperationError.personOnly("Moving the image cache")) {
            try AgentOperation.classify(
                .moveImageCache(ImageCacheMoveRequest(folder: "/Volumes/Samsung T7/Images")), by: "me", media: nil,
                diffs: diffs
            ) { _ in dev }
        }
        // A push sends a template off the Mac and a pull makes one, which only the person does (ADR-0186).
        let reference = RegistryReference(registry: "ghcr.io", repository: "acme/base", tag: "1.0")
        #expect(throws: AgentOperationError.personOnly("Pushing a template to a registry")) {
            try AgentOperation.classify(
                .pushTemplate(ImagePushRequest(template: "dev", reference: reference)), by: "me", media: nil,
                diffs: diffs
            ) { _ in dev }
        }
        #expect(throws: AgentOperationError.personOnly("Pulling a template from a registry")) {
            try AgentOperation.classify(
                .pullTemplate(ImagePullRequest(reference: reference)), by: "me", media: nil, diffs: diffs
            ) { _ in dev }
        }
    }

    // A growth reaches only the Mac's room, which the room check guards; it takes the lease, so that the session's
    // snapshot comes first and Undo gives the disk back with its size (ADR-0088).
    @Test func growingADiskIsLifecycleAndTakesTheLease() throws {
        let operations = try AgentOperation.classify(
            .growDisk(machine: "dev", size: 72 << 30), by: "me", media: nil, diffs: diffs
        ) { _ in dev }
        #expect(operations == [.growDisk(dev)])
        #expect(operations[0].kind == .growDisk && operations[0].kind.rawValue == "grow_disk")
        #expect(operations[0].scopes == [.lifecycle] && operations[0].needsControl && operations[0].question == nil)
        #expect(AgentProfile.operator.allows(.growDisk) && !AgentProfile.readOnly.allows(.growDisk))
    }

    // Removing needs scope network and the lease; each request that adds asks the person too (ADR-0084).
    @Test func forwardsNeedNetworkAndAskForEachAddition() {
        let removal = AgentOperation.forward(dev, adding: [])
        #expect(removal.kind == .forward && removal.scopes == [.network] && removal.needsControl)
        #expect(removal.question == nil)

        let web = PortForward(hostPort: 8080, guestPort: 80)
        let dns = PortForward(transport: .udp, hostPort: 15353, guestPort: 53)
        let addition = AgentOperation.forward(dev, adding: [web, dns])
        #expect(addition.scopes == [.network] && addition.needsControl && !addition.reachesGuest)
        let question = ForwardQuestion(machine: dev.id, machineName: "dev", forwards: [web, dns])
        #expect(addition.question == .forward(question))
        #expect(ApprovalSubject.forward(question).isOneOperation)
        #expect(ApprovalSubject.forward(question).target == .machine(dev.id))
        #expect(
            ApprovalSubject.forward(question).summary
                == "forward localhost:8080 on this Mac to dev's localhost:80, localhost:15353 (udp) on this Mac to "
                + "dev's localhost:53")
    }
}

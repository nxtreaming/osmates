import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The template for agents: its creation boots once in a worker without a window, seals, and joins the library as a
// template; a request that names no machine takes the newest, and a job makes it when there is none (ADR-0162).
extension VirtualMachineSupervisorTests {
    static func sealConsole(_ lines: String...) -> String {
        "[    2.400] cloud-init[512]: Cloud-init v. 25.1 running 'modules:final'\r\n"
            + lines.map { "\(TemplateSeal.consolePrefix)\($0)\r\nCloud-init v. 25.1 finished\r\n" }.joined()
    }

    static func sealFailure(_ words: String) -> ServiceError {
        .installationFailed("The template's set-up said \(guest: words); the console log has what it printed.")
    }

    static let sealStoppedEarly = ServiceError.installationFailed(
        "The template's set-up stopped before it finished; the console log has what it printed.")

    static func agentTemplateRequest(_ name: String = "agent-linux") throws -> MachineRequest {
        MachineRequest(template: try #require(MachineTemplate.named(AgentTemplate.image)), name: name)
    }

    // The set-up's worker checks in and its machine runs.
    func settingUpTemplate(
        _ supervisor: VirtualMachineSupervisor, worker: Int32 = 9, launches: Int = 1
    ) async throws -> (VirtualMachineID, MachineAssignment) {
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == launches }
        let id = try await launchedWorker()
        let assignment = try await supervisor.checkIn(id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        return (id, assignment)
    }

    func sealed(_ id: VirtualMachineID, worker: Int32 = 9, in supervisor: VirtualMachineSupervisor) async throws {
        store.setConsole(Self.sealConsole("sealed"), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(worker)
    }

    @Test func makesTheTemplateForAgentsInOneSetUpBoot() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, assignment) = try await settingUpTemplate(supervisor)

        #expect(assignment.installation != nil && !assignment.opensWindow)
        #expect(assignment.spec.display == nil && assignment.spec.network != nil)
        #expect(assignment.spec.cpuCount == 2 && assignment.spec.memorySize == 1 << 30)
        #expect(await store.seeds[id]?.sealsTemplate == true)
        #expect(await store.records[id]?.phase == .install)
        try await eventually {
            try await state(of: "agent-linux", in: supervisor) == .inProgress(step: .settingUpTemplate, job: nil)
        }
        try await sealed(id, in: supervisor)

        let template = try await creation.value
        #expect(template.isTemplate && template.source?.image == AgentTemplate.image)
        #expect(template.diskSize == 8 << 30 && template.display == nil)
        #expect(await store.configurations[id] == template)
        #expect(await store.staged.isEmpty)
        #expect(control.powerOffCount == 0 && control.stopCount == 0, "the guest turned itself off")
        #expect(try await events(of: id, in: supervisor).last == .created)
        #expect(try await supervisor.agentTemplate() == template)
    }

    @Test func aFailedSealFailsTheCreationWithTheGuestsWords() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, _) = try await settingUpTemplate(supervisor)

        store.setConsole(Self.sealConsole("failed agent: exit 3"), of: id)

        let failure = Self.sealFailure("agent: exit 3")
        await #expect(throws: failure) { try await creation.value }
        #expect(failure.explanation.text.quotesGuest)
        #expect(try await state(of: "agent-linux", in: supervisor) == .interrupted(.failed(failure.explanation)))
        #expect(await store.configurations[id] == nil)
        await #expect(throws: ServiceError.noAgentTemplate) { try await supervisor.agentTemplate() }
    }

    @Test func aStopWithoutTheSealFailsTheCreation() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, _) = try await settingUpTemplate(supervisor)
        store.setConsole(Self.sealConsole(), of: id)

        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        await #expect(throws: Self.sealStoppedEarly) { try await creation.value }
        #expect(await store.configurations[id] == nil)
    }

    @Test func withoutATemplateForAgentsARequestThatNamesNoMachineIsRefused() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("dev", in: supervisor)

        await #expect(throws: ServiceError.noAgentTemplate) { try await supervisor.agentTemplate() }
        await #expect(throws: ServiceError.noAgentTemplate) {
            try await supervisor.clone(CloneRequest(source: nil, name: "work"))
        }
        #expect(ServiceError.noAgentTemplate.explanation.kind == .wrongInput)
    }

    @Test func aCloneThatNamesNoMachineTakesTheNewestAndNeverSeals() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, _) = try await settingUpTemplate(supervisor)
        try await sealed(id, in: supervisor)
        let template = try await creation.value

        let sandbox = try await supervisor.clone(
            CloneRequest(source: nil, name: "work", preset: .agentSandbox))

        #expect(sandbox.origin?.machine == template.id && sandbox.origin?.templateSince == template.templateSince)
        #expect(!sandbox.isTemplate && sandbox.isEphemeral && sandbox.preset == .agentSandbox)
        #expect(sandbox.cpuCount == 2 && sandbox.memorySize == 1 << 30)
        #expect(await store.seeds[sandbox.id]?.sealsTemplate == false, "only the creation's seed seals")
    }

    @Test func aJobMakesItOnceAndAnotherWaitsForIt() async throws {
        let supervisor = makeSupervisor()
        let first = Task { try await supervisor.agentTemplate(making: JobID(), progress: { _ in }) }
        let (id, _) = try await settingUpTemplate(supervisor)
        let notes = Mutex<[JobProgress]>([])
        let second = Task {
            try await supervisor.agentTemplate(
                making: JobID(), progress: { note in notes.withLock { $0.append(note) } })
        }
        try await eventually(every: .milliseconds(5)) { !notes.withLock { $0.isEmpty } }

        try await sealed(id, in: supervisor)

        let made = try await first.value
        #expect(try await second.value == made)
        #expect(made.name == "agent-linux" && made.isTemplate)
        #expect(launcher.launched.count == 1, "one creation")
        #expect(
            notes.withLock { $0 }
                == [JobProgress(message: "Waiting for \(host: "agent-linux"), the template for agents, to be made")])
        #expect(try await supervisor.agentTemplate(making: JobID(), progress: { _ in }) == made)
    }

    @Test func sealedCountsHoweverMuchTheGuestPrintsAfterIt() async throws {
        let supervisor = makeSupervisor()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, _) = try await settingUpTemplate(supervisor)

        store.setConsole(Self.sealConsole("sealed") + Self.shutdownLines(4000), of: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(9)

        #expect(try await creation.value.isTemplate)
    }

    @Test func aJobResumesAnInterruptedCreationOfIt() async throws {
        let supervisor = makeSupervisor()
        exitsOnPowerOff()
        let creation = Task { try await supervisor.createMachine(try Self.agentTemplateRequest()) }
        let (id, _) = try await settingUpTemplate(supervisor)
        store.setConsole(Self.sealConsole("failed account: exit 1"), of: id)
        _ = try? await creation.value
        store.setConsole("", of: id)
        launcher.nextWorker = 10

        let resumed = Task { try await supervisor.agentTemplate(making: JobID(), progress: { _ in }) }
        _ = try await settingUpTemplate(supervisor, worker: 10, launches: 2)
        #expect(await store.restaged == [id])
        #expect(await store.seeds[id]?.sealsTemplate == true, "the disk and the seed staged again")
        try await sealed(id, worker: 10, in: supervisor)

        let template = try await resumed.value
        #expect(template.id == id && template.isTemplate)
    }

    @Test func aNewOneIsNumberedPastAMachineOfItsName() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("agent-linux", in: supervisor)

        let making = Task { try await supervisor.agentTemplate(making: JobID(), progress: { _ in }) }
        let (id, _) = try await settingUpTemplate(supervisor)
        try await sealed(id, in: supervisor)

        #expect(try await making.value.name == "agent-linux-2")
    }
}

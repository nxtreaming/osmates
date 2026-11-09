import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A shut-down machine becomes a template, which never starts or changes; its clones are machines that record it
// (ADR-0161).
extension VirtualMachineSupervisorTests {
    func madeTemplate(in supervisor: VirtualMachineSupervisor, name: String = "base") async throws
        -> MachineConfiguration
    {
        _ = try await createMachine(name, in: supervisor)
        return try await supervisor.makeTemplate(of: name)
    }

    @Test func aTemplateNeverStarts() async throws {
        let supervisor = makeSupervisor()
        let template = try await madeTemplate(in: supervisor)

        #expect(template.isTemplate)
        await #expect(throws: ServiceError.machineIsTemplate("base")) {
            try await supervisor.startMachine(named: "base")
        }
        #expect(launcher.launched.isEmpty)
        #expect(await store.rewrittenSeeds[template.id] == nil, "nothing of its bundle is written")
        #expect(
            ServiceError.machineIsTemplate("base").description
                == "base is a template, which never starts or changes: the machines made from it share its disk. "
                + "Make a machine from it and use that, or turn base back into a machine first.")
    }

    @Test func aTemplateTakesNoSettingSnapshotRevertGrowthOrCompaction() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("base", in: supervisor)
        _ = try await supervisor.createSnapshot(of: "base", named: "clean", includingMemory: false)
        let template = try await supervisor.makeTemplate(of: "base")
        let refusal = ServiceError.machineIsTemplate("base")

        await #expect(throws: refusal) { try await supervisor.change(.cpuCount(4), of: "base") }
        await #expect(throws: refusal) { try await supervisor.change(.recording(.on), of: "base") }
        await #expect(throws: refusal) {
            try await supervisor.changeForwards(
                of: "base", adding: [try PortForward(parsing: "8080:80")], removing: [])
        }
        await #expect(throws: refusal) {
            try await supervisor.createSnapshot(of: "base", named: nil, includingMemory: false)
        }
        await #expect(throws: refusal) { try await supervisor.revert("base", to: "clean") }
        await #expect(throws: refusal) {
            try await supervisor.growDisk(named: "base", to: Self.grownDisk, job: JobID()) { _ in }
        }
        await #expect(throws: refusal) { try await supervisor.compactDisk(named: "base", job: JobID()) { _ in } }

        #expect(try await library.machine(named: "base") == template, "its configuration did not change")
        #expect(try await supervisor.snapshots(of: "base", includingReclaimableBytes: false).count == 1)
        #expect(await store.reverts.isEmpty)
        #expect(await store.compactions.isEmpty)
    }

    // A template's snapshots go as the person's do, and so does the template: what its clones keep is theirs.
    @Test func aTemplateAndItsSnapshotsCanBeDeletedWithoutItsMachines() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("base", in: supervisor)
        _ = try await supervisor.createSnapshot(of: "base", named: "clean", includingMemory: false)
        _ = try await supervisor.makeTemplate(of: "base")
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "base", name: "web"))

        try await supervisor.deleteSnapshot("clean", of: "base")
        try await supervisor.deleteMachine(named: "base")

        #expect(try await supervisor.virtualMachines().map(\.name) == ["web"])
        _ = try await supervisor.startMachine(named: "web")
        #expect(launcher.launched == [clone.id])
    }

    @Test func onlyAShutDownMachineThatStaysBecomesATemplate() async throws {
        let supervisor = makeSupervisor()
        let running = try await createMachine("dev", in: supervisor)
        _ = try await runMachine(running, in: supervisor)
        await #expect(throws: ServiceError.templateRefused("dev", reason: .running)) {
            try await supervisor.makeTemplate(of: "dev")
        }

        _ = try await suspended(supervisor, name: "saved")
        await #expect(throws: ServiceError.templateRefused("saved", reason: .suspended)) {
            try await supervisor.makeTemplate(of: "saved")
        }

        _ = try await createMachine("source", in: supervisor)
        _ = try await supervisor.cloneMachine(CloneRequest(source: "source", name: "throwaway", isEphemeral: true))
        await #expect(throws: ServiceError.templateRefused("throwaway", reason: .temporary)) {
            try await supervisor.makeTemplate(of: "throwaway")
        }
        _ = try await supervisor.cloneMachine(CloneRequest(source: "source", name: "owned", ownerProcess: 4242))
        await #expect(throws: ServiceError.templateRefused("owned", reason: .owned)) {
            try await supervisor.makeTemplate(of: "owned")
        }

        let templates = try await supervisor.library().templates
        #expect(templates.isEmpty)
        await #expect(throws: ServiceError.notATemplate("source")) { try await supervisor.removeTemplate(of: "source") }
    }

    // It has no login to start at, and a second make leaves it as it was.
    @Test func aTemplateStartsAtNoLoginAndStaysAsItWasMade() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("base", in: supervisor)
        _ = try await supervisor.change(.startsAtLogin(true), of: "base")

        let template = try await supervisor.makeTemplate(of: "base")
        #expect(template.startsAtLogin == nil)
        #expect(try await supervisor.makeTemplate(of: "base") == template)
    }

    // The clone is a machine that names the template as it was; one made before it last changed is told apart.
    @Test func itsClonesAreMachinesThatRecordTheTemplate() async throws {
        let supervisor = makeSupervisor()
        let template = try await madeTemplate(in: supervisor)
        let since = try #require(template.templateSince)

        let clone = try await supervisor.cloneMachine(CloneRequest(source: "base", name: "web"))
        #expect(!clone.isTemplate)
        #expect(clone.origin == MachineOrigin(machine: template.id, name: "base", templateSince: since))
        _ = try await supervisor.startMachine(named: "web")
        #expect(launcher.launched == [clone.id])
        #expect(try await library.machine(named: "base").isTemplate)

        var listed = try await supervisor.library().templates
        #expect(listed.map(\.name) == ["base"])
        #expect(listed.first?.machines == [TemplateMachine.Made(id: clone.id, name: "web", current: true)])

        let machine = try await supervisor.removeTemplate(of: "base")
        #expect(!machine.isTemplate)
        #expect(try await supervisor.library().templates.isEmpty)
        try await Task.sleep(for: .seconds(1))
        _ = try await supervisor.makeTemplate(of: "base")
        listed = try await supervisor.library().templates
        #expect(listed.first?.machines == [TemplateMachine.Made(id: clone.id, name: "web", current: false)])
    }
}

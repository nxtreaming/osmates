import Foundation
import OSMatesDomain
import Testing

// ADR-0093 point 6: what the new app offers for each thing the earlier osmatesd runs, and which choice it takes.
@Suite struct UpdatePlanTests {
    static let gibibyte: UInt64 = 1 << 30

    static func machine(
        _ name: String, memory: UInt64 = 4 << 30, refusal: String? = nil, engine: Bool = false,
        revision: String? = "e1", library: Bool = true, state: VirtualMachineState = .running,
        kind: UpdateItemKind = .machine
    ) -> UpdatePlan.Item {
        UpdatePlan.Item(
            id: name, name: name, kind: kind, library: library, engine: engine, engineRevision: revision,
            memory: memory, state: state.rawValue, refusal: refusal)
    }

    func offer(_ plan: UpdatePlan, _ id: String, engine: String? = "e1") -> UpdatePlan.Offer? {
        plan.offers(engineRevision: engine).first { $0.id == id }
    }

    @Test func suspendIsOfferedAndTheDefaultWithoutARefusal() {
        let plan = UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine("debian")])

        let offer = offer(plan, "debian")
        #expect(offer?.choices == [.suspend, .shutDown, .wait] && offer?.defaultChoice == .suspend)
        #expect(offer?.why == nil)
    }

    @Test func aRefusalLeavesShutDownAndWaitWithItsReason() {
        let plan = UpdatePlan(
            phase: .outdated, room: 100 << 30, items: [Self.machine("debian", refusal: "it is still starting")])

        let offer = offer(plan, "debian")
        #expect(offer?.choices == [.shutDown, .wait] && offer?.defaultChoice == .wait)
        #expect(offer?.why == "It cannot be suspended: it is still starting.")
    }

    @Test func anEngineMachineIsSuspendedOnlyAcrossTheSameEngine() {
        let plan = UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine("windows", engine: true)])

        #expect(offer(plan, "windows", engine: "e1")?.defaultChoice == .suspend)
        let changed = offer(plan, "windows", engine: "e2")
        #expect(changed?.choices == [.shutDown, .wait] && changed?.defaultChoice == .wait)
        #expect(changed?.why?.contains("engine") == true)
        #expect(
            offer(plan, "windows", engine: nil)?.defaultChoice == .wait, "a build without a revision is another engine")
    }

    @Test func theRoomCountsTheDefaultsTogetherInNameOrder() {
        // Each takes its memory and 1 GiB: 5 GiB, 5 GiB and 3 GiB, in 9 GiB.
        let plan = UpdatePlan(
            phase: .outdated, room: 9 * Self.gibibyte,
            items: [
                Self.machine("c", memory: 2 * Self.gibibyte), Self.machine("a"), Self.machine("b"),
            ])

        #expect(plan.items.map(\.name) == ["a", "b", "c"])
        #expect(offer(plan, "a")?.defaultChoice == .suspend)
        let second = offer(plan, "b")
        #expect(second?.choices.contains(.suspend) == true && second?.defaultChoice == .wait)
        #expect(second?.why == UpdatePlan.roomForAll)
        #expect(offer(plan, "c")?.defaultChoice == .suspend, "it still fits beside the first")
    }

    @Test func aMachineThatDoesNotFitAloneIsNotOfferedSuspend() {
        let plan = UpdatePlan(phase: .outdated, room: 4 << 30, items: [Self.machine("big", memory: 4 << 30)])

        #expect(offer(plan, "big")?.choices == [.shutDown, .wait])
    }

    @Test func aStoppingMachineWaits() {
        let plan = UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine("debian", state: .stopping)])

        #expect(offer(plan, "debian")?.choices == [.wait])
    }

    @Test func aSpecFileMachineShutsDownOrWaits() {
        let plan = UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine("spec", library: false)])

        let offer = offer(plan, "spec")
        #expect(offer?.choices == [.shutDown, .wait] && offer?.defaultChoice == .wait)
        #expect(offer?.why == UpdatePlan.fromSpecFile)
    }

    @Test func aForeignMachineFollowsItsAnnouncement() {
        let plan = UpdatePlan(
            phase: .serving, room: 100 << 30,
            items: [
                Self.machine("ready", kind: .foreignMachine),
                Self.machine("busy", refusal: "it is shutting down", kind: .foreignMachine),
            ])

        #expect(offer(plan, "ready")?.defaultChoice == .suspend)
        #expect(offer(plan, "busy")?.choices == [.shutDown, .wait])
    }

    @Test func jobsAndHoldingCreationsWaitOrCancel() {
        let plan = UpdatePlan(
            phase: .outdated, room: 100 << 30,
            items: [
                UpdatePlan.Item(id: "job-1", name: "vm exec", kind: .job, state: "running"),
                UpdatePlan.Item(id: "win", name: "win", kind: .creation, state: "Installing Windows"),
                UpdatePlan.Item(
                    id: "deb", name: "deb", kind: .creation, holds: false, state: "Downloading", step: .paused),
            ])

        #expect(offer(plan, "job-1")?.choices == [.wait, .cancel] && offer(plan, "job-1")?.defaultChoice == .wait)
        #expect(offer(plan, "win")?.choices == [.wait, .cancel])
        #expect(offer(plan, "deb")?.choices == [] && offer(plan, "deb")?.defaultChoice == nil)
    }

    @Test func valuesAnotherBuildAddedReadAsTheBootstrapSays() {
        #expect(UpdateChoice(reading: "hibernate") == .wait)
        #expect(UpdateStep(reading: "migrating") == .holds)
        #expect(UpdateItemKind(reading: "volume") == .other)
        let plan = UpdatePlan(
            phase: .outdated, room: 100 << 30,
            items: [UpdatePlan.Item(id: "v", name: "v", kind: .other, state: "busy")])
        #expect(offer(plan, "v")?.choices == [])
    }

    @Test func refusesAChoiceTheItemDoesNotOffer() {
        var ended = Self.machine("old")
        ended.holds = false
        let job = UpdatePlan.Item(id: "job-1", name: "snapshot of debian", kind: .job, state: "running on debian")
        let plan = UpdatePlan(
            phase: .outdated, room: 100 << 30, items: [Self.machine("windows", engine: true), job, ended])

        let refusals = plan.refusals(
            of: ["windows": .suspend, "job-1": .shutDown, "old": .cancel], engineRevision: "e2")

        #expect(refusals.count == 2)
        #expect(refusals.contains { $0.hasPrefix("windows (windows) takes shutDown, wait, not suspend.") })
        #expect(refusals.contains("snapshot of debian (job-1) takes wait, cancel, not shutDown."))
        #expect(plan.refusals(of: ["windows": .shutDown, "job-1": .wait], engineRevision: "e2").isEmpty)
    }

    @Test func holdingLeavesOutWhatEnded() {
        var plan = UpdatePlan(phase: .draining, room: 100 << 30, items: [Self.machine("debian")])
        #expect(plan.holding.map(\.name) == ["debian"])

        plan.items[0].holds = false
        plan.items[0].step = .suspended
        #expect(plan.holding.isEmpty)
    }
}

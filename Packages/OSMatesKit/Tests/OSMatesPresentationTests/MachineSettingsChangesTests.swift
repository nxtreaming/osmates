import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Every pane's changes go one at a time, in order; an answer shows only once no later change waits.
extension MachineSettingsModelTests {
    func tracedModel(_ machine: MachineConfiguration) async throws -> (MachineSettingsModel, TracedService) {
        let traced = TracedService(service)
        let model = MachineSettingsModel(
            machine: machine.id, service: traced, jobs: jobs, memory: memory,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))
        #expect(await model.load())
        return (model, traced)
    }

    func count(_ call: String, in traced: TracedService) -> Int {
        traced.calls.filter { $0 == call }.count
    }

    // The first answer comes back after the person made the second change: the newer value stays.
    @Test func twoFieldsAnsweredInReverseOrderKeepTheNewerValue() async throws {
        let (model, traced) = try await tracedModel(try await machine())
        traced.holdChangeAnswers()

        let processors = Task { await model.setProcessors(4) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        let memory = Task { await model.setMemory(4 << 30) }
        try await eventually(timeout: .seconds(3)) { model.applying == [.processors, .memory] }
        #expect(model.configuration?.cpuCount == 4 && model.configuration?.memorySize == 4 << 30, "shown at once")
        #expect(count("change", in: traced) == 1, "the memory waits for the processors' answer")

        traced.releaseChangeAnswer()
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 && model.applying == [.memory] }
        #expect(model.info?.configuration?.cpuCount == 2, "an answer older than a waiting change replaces nothing")
        #expect(model.configuration?.cpuCount == 4 && model.configuration?.memorySize == 4 << 30)

        traced.stopHoldingChangeAnswers()
        await processors.value
        await memory.value
        #expect(model.applying.isEmpty && model.error(of: .processors) == nil && model.error(of: .memory) == nil)
        #expect(model.info?.configuration?.cpuCount == 4 && model.info?.configuration?.memorySize == 4 << 30)
        let stored = try await library.machine(named: "dev")
        #expect(stored.cpuCount == 4 && stored.memorySize == 4 << 30)
    }

    // A refused change goes back to what osmatesd has, and the changes after it still go.
    @Test func aRefusedChangeShowsItsErrorAndTheNextOneGoes() async throws {
        let (model, traced) = try await tracedModel(try await machine())
        traced.holdChangeAnswers()

        let processors = Task { await model.setProcessors(64) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        let awake = Task { await model.setKeepsMacAwake(true) }
        try await eventually(timeout: .seconds(3)) { model.applying == [.processors, .keepsMacAwake] }
        #expect(model.configuration?.cpuCount == 64 && model.keepsMacAwake)

        traced.stopHoldingChangeAnswers()
        await processors.value
        await awake.value
        #expect(model.error(of: .processors) != nil && model.configuration?.cpuCount == 2)
        #expect(model.keepsMacAwake && model.error(of: .keepsMacAwake) == nil)
        #expect(model.failure == nil)
    }

    // A change from elsewhere made after osmatesd answered the window's shows once the window has that answer.
    @Test func aChangeFromElsewhereShowsOnceTheWindowsChangesAreAnswered() async throws {
        let (model, traced) = try await tracedModel(try await machine())
        traced.holdChangeAnswers()

        let processors = Task { await model.setProcessors(4) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        _ = try await supervisor.change(.keepsMacAwake(true), of: "dev")
        #expect(!model.keepsMacAwake)

        traced.stopHoldingChangeAnswers()
        await processors.value
        #expect(model.keepsMacAwake && model.configuration?.cpuCount == 4)
    }

    // The model reads the machine again once its changes are answered.
    @Test func readsTheMachineOnceTheChangesAreAnswered() async throws {
        let (model, traced) = try await tracedModel(try await machine())
        let infos = count("info", in: traced)

        await model.setProcessors(3)
        await model.setRosetta(true)

        #expect(count("change", in: traced) == 2)
        #expect(count("info", in: traced) == infos + 2, "one read after each answer that left nothing waiting")
        #expect(model.configuration?.cpuCount == 3 && model.rosetta)
    }

    // A growth waits for the changes the person made before it, as osmatesd refuses some while a disk grows.
    @Test func aGrowthWaitsForTheChangesBeforeIt() async throws {
        let (model, traced) = try await tracedModel(try await machine(disk: 64 * Self.gibibyte, available: 1 << 40))
        traced.holdChangeAnswers()

        let processors = Task { await model.setProcessors(4) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        model.storage.proposedSize = 72 * Self.gibibyte
        let growth = Task { await model.storage.grow() }
        try await eventually(timeout: .seconds(3)) { model.applying == [.processors, .disk] }
        #expect(await store.growths.isEmpty)

        traced.stopHoldingChangeAnswers()
        await processors.value
        await growth.value
        #expect(await store.growths.map(\.plan.size) == [72 * Self.gibibyte])
        #expect(model.storage.problem == nil && model.configuration?.cpuCount == 4)
    }

    // A second Grow or Try Again while the first waits for the changes before it starts nothing more.
    @Test func aGrowthWaitingToStartRefusesAnother() async throws {
        let (model, traced) = try await tracedModel(try await machine(disk: 64 * Self.gibibyte, available: 1 << 40))
        traced.holdChangeAnswers()

        let processors = Task { await model.setProcessors(4) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        model.storage.proposedSize = 72 * Self.gibibyte
        let growth = Task { await model.storage.grow() }
        try await eventually(timeout: .seconds(3)) { model.applying == [.processors, .disk] }
        #expect(model.storage.isGrowing && model.storage.job == nil)

        model.storage.proposedSize = 80 * Self.gibibyte
        let refused = Locked(false)
        let again = Task {
            await model.storage.grow()
            await model.storage.askGuestAgain()
            refused.withLock { $0 = true }
        }
        try await eventually(timeout: .seconds(3)) { refused.value }
        try #require(refused.value, "neither waits for the queue")
        #expect(model.applying == [.processors, .disk])

        traced.stopHoldingChangeAnswers()
        await processors.value
        await growth.value
        await again.value
        #expect(await store.growths.map(\.plan.size) == [72 * Self.gibibyte])
        #expect(model.storage.problem == nil && !model.storage.isGrowing && model.storage.job == nil)
        #expect(model.storage.result?.after == 72 * Self.gibibyte)
    }

    // A share osmatesd took keeps its name while a later change waits, so a folder of the same name gets another.
    @Test func aShareTakenWhileAnotherChangeWaitsKeepsItsName() async throws {
        let machine = try await machine()
        try await run(machine)
        let (model, traced) = try await tracedModel(machine)
        traced.holdChangeAnswers()

        let first = Task { await model.addShare(folder: URL(filePath: "/Users/alex/work/src")) }
        try await eventually(timeout: .seconds(3)) { traced.heldChangeAnswers == 1 }
        let awake = Task { await model.setKeepsMacAwake(true) }
        try await eventually(timeout: .seconds(3)) { model.applying == [.newShare, .keepsMacAwake] }
        #expect(model.shares.map(\.share.name) == ["src"] && model.shares.first?.isApplying == true)
        #expect(model.shareName(for: URL(filePath: "/Users/alex/old/src")) == "src 2", "on its way")

        traced.releaseChangeAnswer()
        await first.value
        try await eventually(timeout: .seconds(3)) {
            traced.heldChangeAnswers == 1 && model.applying == [.keepsMacAwake]
        }
        #expect(model.shares.map(\.share.name) == ["src"] && model.shares.first?.isApplying == false)
        try #require(model.shareName(for: URL(filePath: "/Users/alex/old/src")) == "src 2", "taken")
        let second = Task { await model.addShare(folder: URL(filePath: "/Users/alex/old/src")) }
        try await eventually(timeout: .seconds(3)) { model.applying == [.keepsMacAwake, .newShare] }
        #expect(model.shares.map(\.share.name) == ["src", "src 2"])

        traced.stopHoldingChangeAnswers()
        await awake.value
        await second.value
        let stored = try await library.machine(named: "dev").shares
        #expect(stored.map(\.name) == ["src", "src 2"])
        #expect(
            stored.map { $0.folder.path(percentEncoded: false) } == ["/Users/alex/work/src", "/Users/alex/old/src"])
        #expect(model.shares.map(\.share.name) == ["src", "src 2"] && model.error(of: .newShare) == nil)
    }

    // Shut Down where the hardware waits for it, as the Machine menu offers it.
    @Test func offersShutDownWhereTheHardwareWaits() async throws {
        let machine = try await machine()
        #expect(try await !model(machine).offersShutDown)
        try await run(machine)
        let model = try await model(machine)
        #expect(model.offersShutDown && !model.isHardwareEditable)

        await model.shutDown()

        #expect(control.stopCount == 1 && model.error(of: .shutDown) == nil)
    }

    // osmatesd went away after the load: the panes keep what it last gave and take no change until it answers.
    @Test func keepsTheLastSettingsWhileOsmatesdIsAway() async throws {
        let machine = try await machine()
        let model = try await model(machine)
        service.interrupt(with: TestFailure())

        #expect(await !model.load())

        #expect(model.isLoaded && !model.isReachable && model.configuration?.cpuCount == 2)
        service.restart(as: supervisor)
        #expect(await model.load() && model.isReachable)
    }
}

// What a running machine did with a display change it did not show (ADR-0044).
extension MachineSettingsModelTests {
    @Test func showsWhyTheRunningGuestDidNotShowTheSize() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        try await run(machine)
        let model = try await model(machine)

        control.displayOutcomes = [.pending(reason: .noAgent)]
        await model.setDisplay(width: 3840, height: 2400, scale: 2)
        let pending = try #require(model.displayProblem)
        #expect(pending.outcome == .pending(reason: .noAgent) && pending.display.width == 3840)
        #expect(model.configuration?.display?.width == 3840, "osmatesd keeps the size the guest has yet to show")

        control.displayOutcomes = [.failed(reason: "the driver refused it")]
        await model.setDisplay(width: 2880, height: 1800, scale: 2)
        #expect(model.displayProblem?.outcome == .failed(reason: "the driver refused it"))
        #expect(model.error(of: .display) == nil)

        await model.setDisplay(width: 2560, height: 1600, scale: 2)
        #expect(model.displayProblem == nil, "shown")
    }

    // A size from elsewhere replaces the one the guest had yet to show, which the pane then no longer promises.
    @Test func aResizeFromElsewhereEndsAPendingOne() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        try await run(machine)
        let model = try await model(machine)
        control.displayOutcomes = [.pending(reason: .noAgent)]
        await model.setDisplay(width: 3840, height: 2400, scale: 2)
        #expect(model.displayProblem?.display.width == 3840)

        _ = try await supervisor.resizeDisplay(of: "win", width: 2880, height: 1800, scale: 2)
        _ = await model.load()

        #expect(model.displayResult == nil && model.displayProblem == nil)
        #expect(model.configuration?.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
    }

    // A stopped machine starts with the size it was given: nothing to say.
    @Test func aStoppedMachineTakesTheSizeForItsNextStart() async throws {
        let model = try await model(try await windows("win"))

        await model.setDisplay(width: 2880, height: 1800, scale: 2)

        #expect(model.displayResult?.outcome == .pending(reason: .machineStopped) && model.displayProblem == nil)
        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 2880, height: 1800, scale: 2))
    }

    // Each size once: those that fit, the whole screen at the machine's scale, the machine's own when neither.
    @Test func offersTheScreenAndTheMachinesOwnSize() async throws {
        let model = try await model(try await windows("win", display: DisplaySpec(width: 2048, height: 1280, scale: 2)))

        let choices = model.displayChoices(
            screenWidth: 1512, screenHeight: 982, fittingWidth: 1512, fittingHeight: 945)

        #expect(choices.sizes.allSatisfy { $0.scale == 2 && $0.width <= 1512 * 2 && $0.height <= 945 * 2 })
        #expect(choices.screen == DisplaySpec(width: 3024, height: 1964, scale: 2))
        #expect(choices.current == DisplaySpec(width: 2048, height: 1280, scale: 2))
        let listed = try #require(choices.sizes.first)
        await model.setDisplay(width: listed.width, height: listed.height, scale: listed.scale)
        #expect(
            model.displayChoices(screenWidth: 1512, screenHeight: 982, fittingWidth: 1512, fittingHeight: 945)
                .current == nil)
    }

    // Custom… sends a size the machine takes and does not have, at its scale; a machine without a display has none.
    @Test func aCustomSizeChangesTheDisplay() async throws {
        let model = try await model(try await windows("win"))
        var custom = try #require(model.customDisplaySize)
        #expect(custom.width == "2048" && custom.height == "1280" && custom.scale == 2)

        custom.width = "2560"
        custom.height = "1440"
        await model.setDisplay(custom)

        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 2560, height: 1440, scale: 2))
        #expect(model.customDisplaySize?.width == "2560")
        custom.width = "100"
        await model.setDisplay(custom)
        #expect(service.calls("resizeDisplay") == 1, "a size the machine doesn't take is not sent")
        var headless = try await machine("cloud")
        headless.display = nil
        try await store.update(headless)
        #expect(try await self.model(headless).customDisplaySize == nil)
    }

    // An engine machine names its processor while it is shut down; a name its firmware tables cannot carry is refused
    // before it is sent, and a machine on Virtualization.framework has no processor to name (ADR-0096).
    @Test func namesTheProcessorWhileShutDown() async throws {
        let display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        let (model, traced) = try await tracedModel(try await windows("win", display: display))
        #expect(model.processorName == ProcessorModel.standard.name)

        await model.setProcessorName("  Lab CPU  ")

        #expect(model.processorName == "Lab CPU" && model.error(of: .processorName) == nil)
        #expect(try await library.machine(named: "win").processor?.name == "Lab CPU")
        await model.setProcessorName("Lab\u{7}CPU")
        #expect(model.error(of: .processorName) as? ProcessorModelError == .invalidName("Lab\u{7}CPU"))
        #expect(traced.changes == [.processorName("Lab CPU")] && model.processorName == "Lab CPU")
        await model.setProcessorName("Lab CPU")
        #expect(model.error(of: .processorName) == nil, "the name it has clears the problem")
        #expect(try await self.model(try await machine("linux")).processorName == nil)
    }

    @Test func theProcessorNameWaitsForTheMachineToShutDown() async throws {
        let machine = try await windows("win", display: DisplaySpec(width: 2880, height: 1800, scale: 2))
        try await run(machine)
        let model = try await model(machine)
        #expect(!model.isHardwareEditable)

        await model.setProcessorName("Lab CPU")

        #expect(model.error(of: .processorName) as? ServiceError == .settingNeedsStoppedMachine("win"))
        #expect(try await library.machine(named: "win").processor?.name == ProcessorModel.standard.name)
    }
}

import Foundation
import OSMatesDomain

// The set-up's shutdown is the guest's own stop: the runner reports no `stopping` for it (ADR-0072, ADR-0080).
extension VirtualMachineRunner {
    var setsUpMacOS: Bool {
        installation?.setsUpMacOS == true && assignment?.spec.provisioning != nil
    }

    func startSetUp(on machine: any RunningMachine) {
        guard setUp == nil, let provisioning = assignment?.spec.provisioning else { return }
        var setUpTiming = timing.macOSSetUp
        setUpTiming.clock = timing.clock
        let setUp = MacOSSetUp(
            timing: setUpTiming,
            readScreen: { [weak self] in await self?.readMacScreen() },
            perform: { [weak self] actions in
                guard let self else { throw CancellationError() }
                try await self.perform(actions, by: .osmatesd)
            },
            connectSetUpAgent: { try await machine.connectSetUpAgent() },
            guestAgent: { [weak self] wait in
                guard let self else { throw CancellationError() }
                return try await self.withGuestAgent(waiting: wait) { $0 }
            },
            requestStop: { try await machine.requestStop() },
            isStopped: { await !machine.isRunning },
            isHeld: { [weak self] in await self?.isGuestHeld ?? false },
            heldTime: { [weak self] in await self?.heldTime ?? .zero },
            reportStep: { [weak self] step in await self?.reportSetUpStep(step) },
            guestShortcuts: { [weak self] keys, agent in await self?.setUpShortcuts(keys, through: agent) },
            log: log)
        self.setUp = Task { await runSetUp(setUp, as: provisioning) }
    }

    private func runSetUp(_ setUp: MacOSSetUp, as provisioning: GuestProvisioning) async {
        let started = ContinuousClock.now
        do {
            try await setUp.run(
                user: provisioning.user, password: provisioning.password,
                guestSteps: provisioning.locale.map { [localeStep($0)] } ?? [])
            log("The set-up shut macOS down \((ContinuousClock.now - started).spoken) after it started.")
        } catch is CancellationError {
            return
        } catch let failure as MacOSSetUpFailure {
            log("macOS could not be set up at \(failure.step): \(failure)")
            await failSetUp(failure.description)
        } catch {
            log("macOS could not be set up: \(error)")
            await failSetUp(String(describing: error))
        }
    }

    // The language, region, time zone and keyboard; what the guest lacks it skips, and osmatesd records (ADR-0125).
    private func localeStep(_ locale: MacOSLocale) -> MacOSSetUp.GuestStep {
        MacOSSetUp.GuestStep(name: "Setting the language, region, time zone and keyboard") { [weak self] agent in
            let setting = try await agent.setLocale(locale)
            guard let self else { return }
            let notSet = locale.notSet(among: setting.notSet)
            if !notSet.isEmpty {
                let parts =
                    [notSet.timeZone.map { "time zone \($0)" }, notSet.systemLanguage.map { "system language \($0)" }]
                    .compactMap { $0 } + notSet.keyboardLayouts.map { "layout \($0)" }
                self.log("The guest lacks \(parts.joined(separator: ", ")); the set-up leaves those as they were.")
            }
            do {
                try await self.coordinator.reportSetUp(notSet, worker: self.worker, for: self.id)
            } catch {
                self.log("osmatesd did not take what the guest lacks: \(error)")
            }
        }
    }

    // As a restart loop's cut: the machine is turned off at once and reports `failed` alone, with the reason.
    private func failSetUp(_ reason: String) async {
        guard !Task.isCancelled, !isShuttingDown, let machine, await machine.isRunning else { return }
        isForcingStop = true
        forcedState = .failed
        forcedOff = reason
        try? await machine.stop()
    }

    // At the display's size, whose top is the menu bar.
    private func readMacScreen() async -> MacOSSetUp.Screen? {
        guard let machine, let screenReader else { return nil }
        let wait = timing.screenReadWait
        do {
            let shot = try await machine.screenshot(maxPixelSize: nil)
            let lines = try await withDeadline(wait, on: timing.clock) {
                try await screenReader.recognizeText(in: shot.png)
            }
            return MacOSSetUp.Screen(lines: lines, height: shot.height)
        } catch {
            log("The set-up could not read the screen: \(error)")
            return nil
        }
    }
}

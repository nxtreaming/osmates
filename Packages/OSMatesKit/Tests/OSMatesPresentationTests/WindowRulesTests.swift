import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// When a machine's window holds the keyboard (ADR-0048).
@Suite struct CaptureStateTests {
    // A window that is key and whose machine runs.
    func running() -> CaptureState {
        var state = CaptureState()
        _ = state.machineChanged(takesInput: true)
        _ = state.keyChanged(windowIsKey: true)
        return state
    }

    // ADR-0074: a window that opens without the person's request, as a CLI or agent start, takes no keys when it becomes
    // key, from a click, Command-Tab or macOS.
    @Test func anUnattendedWindowOpensReleasedAndDropsKeys() {
        var state = CaptureState(attended: false)
        _ = state.machineChanged(takesInput: true)

        #expect(state.keyChanged(windowIsKey: true) == .none)
        #expect(!state.isCaptured)
        #expect(!state.opensWithDisplayFocus && state.dropsKeys)
        #expect(CaptureState().opensWithDisplayFocus && !CaptureState().dropsKeys)
    }

    @Test func theActivatingMouseDownLeavesTheWindowUnattended() {
        var state = CaptureState(attended: false)
        _ = state.machineChanged(takesInput: true)

        state.mouseDown(inKeyWindow: false)
        #expect(state.dropsKeys)
        _ = state.keyChanged(windowIsKey: true)
        state.mouseDown(inKeyWindow: true)

        #expect(!state.dropsKeys && state.isAttended)
        #expect(!state.isCaptured, "a press on the title bar or the toolbar captures nothing")
    }

    // A window opened in the background whose machine stopped before the person came: Return and ⌘R typed for another
    // app do not press its Start, and a press in it while key gives it the person's attention.
    @Test func aStoppedWindowThePersonNeverCameToStillDropsKeys() {
        var state = CaptureState(attended: false)
        _ = state.machineChanged(takesInput: true)
        _ = state.keyChanged(windowIsKey: true)

        #expect(state.machineChanged(takesInput: false) == .none)

        #expect(state.dropsKeys && !state.canCapture)
        state.mouseDown(inKeyWindow: false)
        #expect(state.dropsKeys)
        state.mouseDown(inKeyWindow: true)
        #expect(!state.dropsKeys && state.isAttended)
    }

    @Test func aClickIntoTheKeyWindowsDisplayCaptures() {
        var state = CaptureState(attended: false)
        _ = state.machineChanged(takesInput: true)
        _ = state.keyChanged(windowIsKey: true)

        state.mouseDown(inKeyWindow: true)

        #expect(state.clickCaptures)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true))
        #expect(!state.dropsKeys)
    }

    // The display takes the focus only from the person, so a window it reaches some other way has them too.
    @Test func aDisplayWithTheFocusHasThePersonsAttention() {
        var state = CaptureState(attended: false)
        _ = state.machineChanged(takesInput: true)
        _ = state.keyChanged(windowIsKey: true)

        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true))
        #expect(state.isAttended)
    }

    @Test func osmatesdsShowGivesTheDisplayTheFocusOnce() {
        var unattended = CaptureState(attended: false)
        var attended = CaptureState()
        var cameByTheDock = CaptureState(attended: false)
        cameByTheDock.personCame()

        let first = unattended.shownForThePerson()
        let second = unattended.shownForThePerson()
        #expect(first && !second)
        #expect(!unattended.dropsKeys)
        let alreadyAttended = attended.shownForThePerson()
        let alreadyCame = cameByTheDock.shownForThePerson()
        #expect(!alreadyAttended && !alreadyCame && !cameByTheDock.dropsKeys)
    }

    @Test func capturesWhenTheDisplayTakesFocusInTheKeyWindow() {
        var state = running()
        #expect(!state.isCaptured)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true))
        #expect(state.isCaptured)
    }

    @Test func capturesOnAClickIntoTheDisplay() {
        var state = running()
        #expect(state.clickCaptures)
        _ = state.machineChanged(takesInput: false)
        #expect(!state.clickCaptures, "a paused or stopped machine takes no keys")
    }

    @Test func releaseMovesFocusToTheDisplayArea() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        #expect(state.personReleases() == .released)
        #expect(!state.displayHasFocus)
        #expect(state.focusChanged(displayHasFocus: false) == .none)
    }

    @Test func releasesWhenTheWindowResignsKey() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        #expect(state.keyChanged(windowIsKey: false) == .released)
    }

    @Test func capturesAgainWhenTheWindowBecomesKey() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        _ = state.keyChanged(windowIsKey: false)
        #expect(state.keyChanged(windowIsKey: true) == .captured(announces: false))
    }

    @Test func staysReleasedAfterAPersonsReleaseWhenTheWindowBecomesKey() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        _ = state.personReleases()
        _ = state.keyChanged(windowIsKey: false)
        #expect(state.keyChanged(windowIsKey: true) == .none)
        #expect(!state.isCaptured)
    }

    @Test func releasesWhenTheMachinePausesOrStops() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        #expect(state.machineChanged(takesInput: false) == .released)
        #expect(state.machineChanged(takesInput: true) == .captured(announces: false))
    }

    @Test func announcesAtTheFirstCaptureAndAfterAPersonsRelease() {
        var state = running()
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true))
        _ = state.personReleases()
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true))
    }

    @Test func announcesNothingWhenFocusReturns() {
        var state = running()
        _ = state.focusChanged(displayHasFocus: true)
        _ = state.keyChanged(windowIsKey: false)
        #expect(state.keyChanged(windowIsKey: true) == .captured(announces: false))
    }

    @Test func menuTitleFollowsTheState() {
        var state = running()
        #expect(state.menuItem == .captureKeyboard && state.canCapture)
        _ = state.focusChanged(displayHasFocus: true)
        #expect(state.menuItem == .releaseKeyboard)
        _ = state.machineChanged(takesInput: false)
        #expect(state.menuItem == .captureKeyboard && !state.canCapture)
    }
}

// The menu bar and the Dock in full screen, as NSApplication.PresentationOptions documents them (ADR-0048).
@Suite struct FullScreenPresentationTests {
    @Test func hidesMenuBarAndDockWhileCapturedInFullScreen() {
        let presentation = FullScreenPresentation(isFullScreen: true, isCaptured: true)
        #expect(presentation.menuBar == .hidden && presentation.dock == .hidden)
    }

    @Test func autoHidesMenuBarAndDockWhenReleasedInFullScreen() {
        let presentation = FullScreenPresentation(isFullScreen: true, isCaptured: false)
        #expect(presentation.menuBar == .autoHidden && presentation.dock == .autoHidden)
    }

    @Test func changesNothingOutsideFullScreen() {
        let presentation = FullScreenPresentation(isFullScreen: false, isCaptured: true)
        #expect(presentation.menuBar == .shown && presentation.dock == .shown)
    }

    // A hidden menu bar needs a hidden Dock, and an auto-hidden one a Dock that hides or auto-hides; turning the app
    // switcher off needs a Dock that hides or auto-hides (ADR-0054).
    @Test func everyResultFollowsTheDocumentedRules() {
        for isFullScreen in [false, true] {
            for isCaptured in [false, true] {
                for takesCommandTab in [false, true] {
                    let presentation = FullScreenPresentation(
                        isFullScreen: isFullScreen, isCaptured: isCaptured, takesCommandTab: takesCommandTab)
                    switch presentation.menuBar {
                    case .shown: break
                    case .hidden: #expect(presentation.dock == .hidden)
                    case .autoHidden: #expect(presentation.dock != .shown)
                    }
                    if presentation.disablesProcessSwitching {
                        #expect(presentation.dock != .shown)
                    }
                }
            }
        }
    }

    @Test func engineFullScreenDisablesProcessSwitchingOnlyWhileCaptured() {
        #expect(
            FullScreenPresentation(isFullScreen: true, isCaptured: true, takesCommandTab: true).disablesProcessSwitching
        )
        #expect(
            !FullScreenPresentation(isFullScreen: true, isCaptured: false, takesCommandTab: true)
                .disablesProcessSwitching)
        #expect(
            !FullScreenPresentation(isFullScreen: false, isCaptured: true, takesCommandTab: true)
                .disablesProcessSwitching)
        #expect(!FullScreenPresentation(isFullScreen: true, isCaptured: true).disablesProcessSwitching)
    }
}

// What the toolbar, the Machine menu and the Dock menu offer (ADR-0048).
@Suite struct MachineCommandsTests {
    let windows = MachineTraits(engine: .hypervisor, system: .windows, origin: .library(isEphemeral: false))
    let mac = MachineTraits(engine: .virtualization, system: .macOS, origin: .library(isEphemeral: false))
    let specFile = MachineTraits(engine: .virtualization, system: .linux, origin: .specFile)

    func commands(
        _ state: VirtualMachineState, _ reason: PauseReason? = nil, traits: MachineTraits? = nil
    ) -> MachineCommands {
        MachineCommands(MachineReport(state: state, pauseReason: reason), traits: traits ?? windows)
    }

    // Start's Option alternate is a Windows machine's on the engine, a library one's to start (ADR-0114).
    @Test func startsWindowsOnItsBasicDisplay() {
        #expect(windows.hasBasicDisplayStart && windows.canStartWithBasicDisplay)
        #expect(!mac.hasBasicDisplayStart && !specFile.canStartWithBasicDisplay)
        var clone = windows
        clone.origin = .library(isEphemeral: true)
        #expect(clone.hasBasicDisplayStart && !clone.canStartWithBasicDisplay)
        clone.origin = nil
        #expect(!clone.canStartWithBasicDisplay)
    }

    // A shut-down machine's window takes a snapshot of its disks: its sheet reads the engine's snapshotMemory.
    @Test func startWhenStopped() {
        let stopped = commands(.stopped)
        #expect(stopped.primary == .start && stopped.canDoPrimary)
        #expect(!stopped.canShutDown && !stopped.canForceStop && stopped.canTakeSnapshot)
        #expect(!stopped.actions.snapshotMemory.canInclude)
        var clone = windows
        clone.origin = .library(isEphemeral: true)
        #expect(!commands(.stopped, traits: clone).canDoPrimary, "osmatesd deletes a throwaway clone")
        #expect(commands(.stopped, traits: specFile).canDoPrimary)
        var unknown = windows
        unknown.origin = nil
        #expect(!commands(.stopped, traits: unknown).canDoPrimary, "library or spec file is not known yet")
    }

    @Test func pauseWhenRunning() {
        let running = commands(.running)
        #expect(running.primary == .pause && running.canDoPrimary)
        #expect(!commands(.starting).canDoPrimary)
    }

    @Test func resumeWhenPausedByThePerson() {
        let paused = commands(.paused, .person)
        #expect(paused.primary == .resume && paused.canDoPrimary)
    }

    // ADR-0111: one rule for the window's Resume and the menu bar extra's.
    @Test func resumeFollowsWhatThePersonCanLift() {
        let reasons: [PauseReason] = [
            .person, .volumeFull(path: "/v/disk.img"), .volumeLow(path: "/v/disk.img", resumesAt: 6 << 30),
            .tpmStateUnsaved(path: "/v/tpm", reason: "Permission denied"), .hostAsleep,
        ]
        for reason in reasons {
            #expect(commands(.paused, reason).canDoPrimary == reason.personCanLift, "\(reason)")
        }
    }

    @Test func noResumeOrShutDownWhileTheHostDiskIsFull() {
        let held = commands(.paused, .volumeFull(path: "/v/disk.img"))
        #expect(held.primary == .resume && !held.canDoPrimary)
        #expect(!held.canShutDown && !held.canTakeSnapshot)
        #expect(held.canForceStop)
    }

    // The guest shuts down on the room it kept; it resumes and takes snapshots only once the volume has room (ADR-0073).
    @Test func shutsDownAMachinePausedForRoom() {
        let held = commands(.paused, .volumeLow(path: "/v/disk.img", resumesAt: 6 << 30))
        #expect(held.canShutDown && held.canForceStop)
        #expect(held.primary == .resume && !held.canDoPrimary)
        #expect(!held.canTakeSnapshot && !held.canSendKeys)
    }

    // Only a full wake shows the window, so the Mac is awake; snapshots and suspends stay the person's (ADR-0109).
    @Test func resumesAndShutsDownAMachineHeldWhileTheMacSleeps() {
        let held = MachineCommands(
            MachineReport(state: .paused, pauseReason: .hostAsleep, canSuspend: true), traits: windows)
        #expect(held.primary == .resume && held.canDoPrimary && held.canShutDown)
        #expect(!held.canTakeSnapshot && !held.canSuspend)
    }

    @Test func shutDownWhileRunningOrPausedByThePerson() {
        #expect(commands(.running).canShutDown)
        #expect(commands(.paused, .person).canShutDown)
        #expect(!commands(.stopping).canShutDown && commands(.stopping).canForceStop)
    }

    @Test func snapshotNeedsALibraryMachine() {
        #expect(commands(.running).canTakeSnapshot)
        #expect(!commands(.running, traits: specFile).canTakeSnapshot)
    }

    @Test func snapshotWhilePausedByThePerson() {
        #expect(commands(.paused, .person).canTakeSnapshot)
    }

    // Its saved memory goes into the snapshot, as the sheet asks (ADR-0064).
    @Test func snapshotOfASuspendedMachine() {
        let suspended = commands(.suspended)
        #expect(suspended.canTakeSnapshot && suspended.actions.snapshotMemory.includesByDefault)
    }

    // A throwaway clone is deleted when it stops: osmatesd does not restart it, and it keeps no snapshots.
    @Test func aThrowawayCloneNeitherRestartsNorTakesSnapshots() {
        var clone = windows
        clone.origin = .library(isEphemeral: true)
        let running = commands(.running, traits: clone)
        #expect(!running.canRestart && !running.canTakeSnapshot)
        #expect(running.canShutDown && running.canForceStop)
    }

    // A start the window waits for is not started again.
    @Test func aStartInFlightIsNotRepeated() {
        let starting = MachineCommands(MachineReport(state: .stopped), traits: windows, isStarting: true)
        #expect(starting.primary == .start && !starting.canDoPrimary)
    }

    @Test func keysOnlyWhileRunning() {
        #expect(commands(.running).canSendKeys)
        #expect(!commands(.paused, .person).canSendKeys)
        #expect(!commands(.paused, .person).takesInput)
    }

    @Test func clipboardOnEverySystem() {
        #expect(windows.hasClipboard && specFile.hasClipboard && mac.hasClipboard, "specFile is a Linux machine's")
    }

    @Test func toolbarIdentifierPerGuestSystem() {
        #expect(windows.toolbarIdentifier == "com.osmates.OSMates.machine.windows")
        #expect(mac.toolbarIdentifier == "com.osmates.OSMates.machine.macOS")
        #expect(windows.toolbarIdentifier != specFile.toolbarIdentifier)
    }

    @Test func shortcutStylesButForAMac() {
        #expect(windows.hasShortcutStyles && specFile.hasShortcutStyles && !mac.hasShortcutStyles)
    }

    @Test func sendKeysGroupsAndTheKeysAMacKeyboardLacks() {
        #expect(windows.sendKeys.first == [.controlAltDelete, .taskManager])
        #expect(windows.lackingKeys.contains(.printScreen) && mac.lackingKeys.isEmpty && specFile.lackingKeys.isEmpty)
        let accelerated = MachineTraits(engine: .virtualization, system: .linux, acceleratedGraphics: true)
        #expect(accelerated.lackingKeys.contains(.printScreen), "the guest agent's keyboard (ADR-0175)")
    }
}

// Whether a window stays once its machine stops (ADR-0048).
@Suite struct StopPolicyTests {
    let library = MachineTraits(engine: .hypervisor, system: .windows, origin: .library(isEphemeral: false))

    // Shut Down or Force Stop from the window or its Dock menu, or the guest's own shutdown.
    @Test func keepsTheWindowAfterAStopOsmatesdDidNotAskFor() {
        #expect(
            StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: true, traits: library, machineIsRunning: false))
    }

    @Test func keepsAVisibleWindowOfASpecFileMachine() {
        var specFile = library
        specFile.origin = .specFile
        #expect(
            StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: true, traits: specFile, machineIsRunning: false)
        )
    }

    @Test func endsAfterAStopThroughOsmatesdOrQuit() {
        #expect(
            !StopPolicy.keepsWindow(
                isTerminating: true, windowIsVisible: true, traits: library, machineIsRunning: false))
    }

    // A machine still starting cannot be stopped, so the worker ends with it, window and all (ADR-0078).
    @Test func endsWithAMachineItCouldNotLetGo() {
        #expect(
            !StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: true, traits: library, machineIsRunning: true))
    }

    @Test func endsWithAHiddenWindow() {
        #expect(
            !StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: false, traits: library, machineIsRunning: false))
    }

    @Test func endsForAnEphemeralMachine() {
        var clone = library
        clone.origin = .library(isEphemeral: true)
        #expect(
            !StopPolicy.keepsWindow(isTerminating: false, windowIsVisible: true, traits: clone, machineIsRunning: false)
        )
    }

    @Test func endsWhileOsmatesdHasNotDescribedTheMachine() {
        var unknown = library
        unknown.origin = nil
        #expect(
            !StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: true, traits: unknown, machineIsRunning: false)
        )
    }

    // Force Stop warns while Windows works on its shutdown (ADR-0060).
    @Test func warnsOfWhatAForcedStopBreaks() {
        let since = Date.now
        var report = MachineReport(state: .stopping)
        #expect(StopPolicy.forceStopWarning(report) == .powerCut)

        report.shutdownWait = ShutdownWait(work: .shuttingDown, since: since)
        #expect(StopPolicy.forceStopWarning(report) == .shutdown)

        report.shutdownWait = ShutdownWait(work: .installingUpdates, percent: 19, since: since)
        #expect(StopPolicy.forceStopWarning(report) == .updates)
    }

    // The window's Shut Down that sees the update screen warns too.
    @Test func warnsOfUpdatesWhileTheMachineRuns() {
        let report = MachineReport(
            state: .running, isShutDownRequested: true,
            shutdownWait: ShutdownWait(work: .installingUpdates, since: .now))

        #expect(StopPolicy.forceStopWarning(report) == .updates)
    }

    // Its machine joins the library once the worker has exited, and starts in a new window (ADR-0063).
    @Test func anInstallationsWindowNeverStays() {
        var installation = library
        installation.origin = .installation
        #expect(
            !StopPolicy.keepsWindow(
                isTerminating: false, windowIsVisible: true, traits: installation, machineIsRunning: false))
        let stopped = MachineCommands(MachineReport(state: .stopped), traits: installation)
        #expect(stopped.primary == .start && !stopped.canDoPrimary)
        #expect(!stopped.canTakeSnapshot && !stopped.actions.allows(.showSnapshots))
    }
}

// The display at its aspect ratio in the window (ADR-0048).
@Suite struct DisplayLayoutTests {
    @Test func fitsTheShownAspectWithBars() {
        let frame = DisplayLayout.frame(
            width: 1600, height: 1000, in: CGRect(x: 0, y: 0, width: 1000, height: 1000), backingScale: 2)
        #expect(frame == CGRect(x: 0, y: 187.5, width: 1000, height: 625))
    }

    @Test func fillsWhenAspectsMatch() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(DisplayLayout.frame(width: 2880, height: 1800, in: bounds, backingScale: 2) == bounds)
    }

    @Test func roundsToBackingPixels() {
        let frame = DisplayLayout.frame(
            width: 1000, height: 333, in: CGRect(x: 0, y: 0, width: 501, height: 400), backingScale: 2)
        for value in [frame.minX, frame.minY, frame.width, frame.height] {
            #expect((value * 2).rounded() == value * 2)
        }
        #expect(frame.width <= 501)
    }
}

// Machine > Suspend and the Dock menu's Suspend, and a suspended machine's window (ADR-0064).
extension MachineCommandsTests {
    func commands(_ report: MachineReport, traits: MachineTraits? = nil) -> MachineCommands {
        MachineCommands(report, traits: traits ?? windows)
    }

    @Test func enablesSuspendOnlyWhenTheMachineCanSave() {
        #expect(commands(MachineReport(state: .running, canSuspend: true)).canSuspend)
        #expect(commands(MachineReport(state: .paused, pauseReason: .person, canSuspend: true)).canSuspend)
        #expect(!commands(MachineReport(state: .running, canSuspend: false)).canSuspend, "no place or no saving")
        #expect(
            !commands(MachineReport(state: .paused, pauseReason: .volumeFull(path: "/v"), canSuspend: true))
                .canSuspend)
        #expect(!commands(MachineReport(state: .running, isTakingSnapshot: true, canSuspend: true)).canSuspend)
        for state in [VirtualMachineState.starting, .stopping, .stopped, .failed, .suspended] {
            #expect(!commands(MachineReport(state: state, canSuspend: true)).canSuspend, "\(state)")
        }
    }

    @Test func enablesShutDownWhileRunning() {
        #expect(commands(MachineReport(state: .running, canSuspend: true)).canShutDown)
        #expect(!commands(MachineReport(state: .starting, canSuspend: true)).canShutDown)
    }

    @Test func aSuspendedMachineStartsAgain() {
        let suspended = commands(.suspended)
        #expect(suspended.primary == .start && suspended.canDoPrimary)
        #expect(!suspended.canShutDown && !suspended.canForceStop && !suspended.canSendKeys)
    }

    // Its agent's lease stays, but nothing runs to take from the agent or give back until it resumes.
    @Test func aSuspendedMachineOffersOnlyTheEndOfItsAgentsSession() {
        var paused = Self.lease
        paused.pausedSince = .now
        for lease in [Self.lease, paused] {
            let suspended = commands(MachineReport(state: .suspended, control: ControlState(lease)))
            #expect(!suspended.canTakeControl && !suspended.canResumeAgent && !suspended.agentDrives)
            #expect(suspended.canEndAgentSession)
        }
    }
}

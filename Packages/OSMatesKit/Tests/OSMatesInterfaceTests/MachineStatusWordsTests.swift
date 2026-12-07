import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct MachineStatusWordsTests {
    static let phases: [MachineStatus.Phase] = [
        .creating(CreationProgress(.downloading(received: 1, total: 2))), .creationStopped, .waitingToStart, .starting,
        .running, .paused(nil), .paused(.hostAsleep), .stopping, .stopped, .failed, .suspended,
    ]

    static let overlays: [MachineStatus.Overlay] = [
        .otherBuild("0.4.0"), .installationPaused, .savingMemory, .installingUpdates(percent: 40),
        .installingUpdates(percent: nil), .shuttingDown, .didNotShutDown, .takingSnapshot, .installingDrivers,
        .basicDisplay, .recovery, .vulkanOffUntilRestart, .network(.off), .network(.detached),
        .network(.restricted(mode: .blocked)),
        .network(.noAddress), .agent(name: "Claude Code", isPaused: false), .agent(name: "Claude Code", isPaused: true),
        .recorded, .microphone,
    ]

    @Test(arguments: phases)
    func everyPhaseHasAWordAndASymbolSFSymbolsHas(_ phase: MachineStatus.Phase) {
        #expect(!phase.title().isEmpty)
        #expect(
            NSImage(systemSymbolName: phase.symbolName, accessibilityDescription: nil) != nil, "\(phase.symbolName)")
    }

    @Test(arguments: overlays)
    func everyOverlayHasAWordAndASymbolSFSymbolsHas(_ overlay: MachineStatus.Overlay) {
        #expect(!overlay.title.isEmpty)
        #expect(NSImage(systemSymbolName: overlay.symbolName, accessibilityDescription: nil) != nil)
    }

    @Test func phasesUseOneWordEach() {
        let words = [
            MachineStatus.Phase.creationStopped, .waitingToStart, .starting, .running, .paused(nil), .stopping,
            .stopped,
            .failed, .suspended,
        ]
        .map { $0.title() }
        #expect(
            words == [
                "Creation Stopped", "Waiting to Start", "Starting", "Running", "Paused", "Shutting Down", "Stopped",
                "Failed", "Suspended",
            ])
    }

    @Test func aCreationShowsItsStepAndHowFarItIs() {
        let download = MachineStatus.Phase.creating(CreationProgress(.downloading(received: 34, total: 100)))
        #expect(download.title() == "Downloading \(Formats.percent(0.34))")
        let windows = MachineStatus.Phase.creating(CreationProgress(.installingWindows))
        #expect(windows.title(system: .windows) == "Installing Windows")
        let macOS = MachineStatus.Phase.creating(CreationProgress(.installingMacOS(fraction: 0.5)))
        #expect(macOS.title(system: .macOS) == "Installing macOS \(Formats.percent(0.5))")
        let omarchy = MachineStatus.Phase.creating(CreationProgress(.installingLinux(installer: .omarchy)))
        #expect(omarchy.title(system: .linux) == "Installing Omarchy")
        #expect(MachineStatus.Phase.creating(CreationProgress(.preparing)).title() == "Preparing")
    }

    @Test func aListedStateReadsTheEngine() {
        #expect(
            MachineStatus.Phase(MachineCondition.Phase(LibraryEntry.State.interrupted(.installerStopped)))
                == .creationStopped)
        #expect(MachineStatus.Phase(MachineCondition.Phase(VirtualMachineState.failed)).title() == "Failed")
        #expect(MachineStatus.Phase(MachineCondition.Phase(VirtualMachineState.stopping)).title() == "Shutting Down")
    }

    // The window said Shut Down for a stopped machine and Stopped for a failed one.
    @Test func theWindowSaysStoppedAndFailedAsTheLibraryDoes() {
        #expect(status(.stopped).windowSubtitle == "Stopped")
        #expect(status(.failed).windowSubtitle == "Failed")
        #expect(status(.running).windowSubtitle == nil)
        #expect(status(.suspended).windowSubtitle == "Suspended")
        #expect(status(.starting).windowSubtitle == "Starting")
    }

    // ADR-0193 point 7: a run whose Linux guest's 3D driver needs 4 KiB pages it does not have.
    @Test func theWindowSaysVulkanWaitsForARestart() {
        let report = MachineReport(state: .running, vulkanOffUntilRestart: true)
        #expect(MachineStatus(MachineCondition(report)).windowSubtitle == "Vulkan Off Until Restart")
    }

    @Test func whatTheMachineIsBusyWithComesBeforeItsPhase() {
        var condition = MachineCondition(phase: .running, isShutDownRequested: true, isSuspending: true)
        #expect(MachineStatus(condition).windowSubtitle == "Saving Memory")
        condition.isSuspending = false
        condition.shutdownWait = ShutdownWait(work: .installingUpdates, percent: 40, since: .now)
        #expect(MachineStatus(condition).windowSubtitle == "Installing Updates \(Formats.percent(0.4))")
        condition.shutdownWait = nil
        #expect(MachineStatus(condition).windowSubtitle == "Shutting Down")
        let snapshot = MachineCondition(phase: .running, isSnapshotPending: true, network: .off)
        #expect(MachineStatus(snapshot).windowSubtitle == "Taking Snapshot")
        #expect(MachineStatus(MachineCondition(phase: .running, network: .off)).windowSubtitle == "No Network")
        let agent = MachineCondition(
            phase: .running, agent: .init(name: "Codex", isPaused: false), usesMicrophone: true)
        #expect(MachineStatus(agent).windowSubtitle == nil)
    }

    @Test func aPausedMachineSaysWhatHoldsIt() {
        #expect(status(.paused, reason: .hostAsleep).windowSubtitle == "Paused: the Mac is asleep")
        #expect(status(.paused, reason: .person).windowSubtitle == "Paused")
        let other = MachineCondition(phase: .paused, pauseReason: .hostAsleep, otherBuild: "0.4.0")
        #expect(MachineStatus(other).windowSubtitle == "Runs OSMates 0.4.0; suspend or quit it to finish the update")
        #expect(MachineStatus.pausedDetail(.person) == nil)
        #expect(MachineStatus.pausedDetail(.hostAsleep) == "It continues by itself once the Mac is awake.")
    }

    @Test func voiceOverReadsTheOverlaysAfterThePhase() {
        let condition = MachineCondition(
            phase: .running, agent: .init(name: "Claude Code", isPaused: false), isRecorded: true)
        let details = MachineStatus(condition).details
        #expect(details.contains("Claude Code is using it"))
        #expect(details.contains("Recorded"))
        #expect(MachineStatus(MachineCondition(phase: .stopped)).details.isEmpty)
    }

    private func status(_ phase: MachineCondition.Phase, reason: PauseReason? = nil) -> MachineStatus {
        MachineStatus(MachineCondition(phase: phase, pauseReason: reason))
    }
}

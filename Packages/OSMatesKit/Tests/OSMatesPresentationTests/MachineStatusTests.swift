import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// One phase and its overlays, in the order a status line names them, whichever surface reads the machine (ADR-0047).
@Suite struct MachineStatusTests {
    typealias M = MachineScenario

    @Test func failedIsFailedEverywhere() throws {
        let failed = M(state: .failed)
        #expect(MachineStatus(failed.windowCondition).phase == .failed)
        #expect(try #require(failed.entry).status.phase == .failed)
        #expect(MachineStatus(M(state: .stopped).windowCondition).phase == .stopped)
    }

    @Test func aPauseSaysWhy() {
        let held = PauseReason.volumeFull(path: "/m/disk.img")
        #expect(MachineStatus(M(state: .paused, pause: held).windowCondition).phase == .paused(held))
        #expect(MachineStatus(M(state: .paused, pause: .hostAsleep).windowCondition).phase == .paused(.hostAsleep))
    }

    @Test func aCreationIsItsStep() throws {
        let entry = try creationEntry(.inProgress(step: .downloading(received: 34, total: 100), job: JobID()))
        guard case .creating(let progress) = entry.status.phase else {
            Issue.record("a creation's step")
            return
        }
        #expect(progress.phase == .downloading && progress.fraction == 0.34)
        #expect(try creationEntry(.interrupted(.installerStopped)).status.phase == .creationStopped)
        let waiting = try #require(M(state: .starting, waitsInLine: true).entry)
        #expect(waiting.status.phase == .waitingToStart)
    }

    // The window's subtitle names the first: a shutdown it asked for, Windows' updates on the way, a snapshot, drivers,
    // the basic display, then the network.
    @Test func overlaysComeInTheOrderALineNamesThem() {
        var condition = M(state: .running).windowCondition
        condition.isShutDownRequested = true
        condition.shutdownWait = ShutdownWait(work: .installingUpdates, percent: 19, since: .now)
        condition.isSnapshotPending = true
        condition.showsBasicDisplay = true
        condition.network = .noAddress
        condition.agent = MachineCondition.Agent(name: "claude-code", isPaused: false)
        condition.isRecorded = true
        condition.usesMicrophone = true
        #expect(
            MachineStatus(condition).overlays == [
                .installingUpdates(percent: 19), .shuttingDown, .takingSnapshot, .basicDisplay, .network(.noAddress),
                .agent(name: "claude-code", isPaused: false), .recorded, .microphone,
            ])
    }

    // ADR-0237: the window's run started in macOS Recovery, which its subtitle names in place of Running.
    @Test func aRunInRecovery() {
        var report = MachineReport(state: .running, isInRecovery: true)
        #expect(MachineStatus(MachineCondition(report)).overlays == [.recovery])
        report.isInRecovery = false
        #expect(MachineStatus(MachineCondition(report)).overlays.isEmpty)
        #expect(MachineStatus(MachineCondition(MachineReport(state: .stopped, isInRecovery: true))).overlays.isEmpty)
    }

    // ADR-0193 point 7: the window's run lacks the 4 KiB pages its Linux guest's 3D driver needs for Vulkan.
    @Test func aRunWhoseVulkanWaitsForARestart() {
        var report = MachineReport(state: .running, vulkanOffUntilRestart: true)
        #expect(MachineStatus(MachineCondition(report)).overlays == [.vulkanOffUntilRestart])
        report.vulkanOffUntilRestart = false
        #expect(MachineStatus(MachineCondition(report)).overlays.isEmpty)
    }

    @Test func aStopSavesMemoryOrWaitsForUpdates() {
        var condition = M(state: .stopping).windowCondition
        condition.isSuspending = true
        #expect(MachineStatus(condition).overlays == [.savingMemory])
        condition.isSuspending = false
        condition.shutdownWait = ShutdownWait(work: .installingUpdates, since: .now)
        #expect(MachineStatus(condition).overlays == [.installingUpdates(percent: nil)])
        condition.shutdownWait = ShutdownWait(work: .shuttingDown, since: .now)
        #expect(MachineStatus(condition).overlays.isEmpty)
    }

    // ADR-0093 point 14: a machine a worker of another build runs says so while it runs.
    @Test func anOlderBuildWhileItRuns() {
        var condition = M(state: .running).windowCondition
        condition.otherBuild = "0.9.1"
        #expect(MachineStatus(condition).overlays == [.otherBuild("0.9.1")])
        condition.phase = .stopped
        #expect(MachineStatus(condition).overlays.isEmpty)
    }

    // A running or paused guest's network warning, or No Network; a connected one says nothing (ADR-0078).
    @Test func theNetworkWarnsOnlyWhileItRuns() {
        var condition = M(state: .running).windowCondition
        for network in [GuestNetwork.off, .noAddress, .detached, .restricted(mode: .blocked)] {
            condition.network = network
            #expect(MachineStatus(condition).overlays == [.network(network)], "\(network)")
        }
        for network in [GuestNetwork.connected, .unchecked(reason: "no agent"), .restricted(mode: .allowlist)] {
            condition.network = network
            #expect(MachineStatus(condition).overlays.isEmpty, "\(network)")
        }
        condition.network = .noAddress
        condition.phase = .stopped
        #expect(MachineStatus(condition).overlays.isEmpty)
    }

    @Test func aPausedInstallationSaysSo() throws {
        let request = MachineRequest(
            name: "win", image: "windows-11", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30)
        let status = CreationStatus(
            creation: MachineCreation(request: request), state: .inProgress(step: .installingWindows, job: nil),
            pauseReason: "the volume is full")
        let entry = try #require(
            LibraryEntry.items(from: LibraryListing(machines: [], creations: [status]), templates: []).first)
        #expect(entry.status.overlays == [.installationPaused])
    }
}

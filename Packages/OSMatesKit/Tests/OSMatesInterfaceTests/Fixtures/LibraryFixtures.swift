import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesPresentation

// Synthetic fixtures keep personal data out of screenshots.
@MainActor
enum LibraryFixtures {
    static let gib: UInt64 = 1 << 30

    static func configuration(
        _ name: String, system: GuestOperatingSystem, display: Bool, ephemeral: Bool = false
    ) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: system, cpuCount: 4, memorySize: 8 * gib, diskSize: 64 * gib, network: nil,
            display: display ? DisplaySpec(width: 1920, height: 1080) : nil, account: GuestAccount(user: "ana"),
            isEphemeral: ephemeral)
    }

    static func machine(
        _ name: String, _ system: GuestOperatingSystem, _ state: VirtualMachineState, display: Bool = true,
        ephemeral: Bool = false, inLibrary: Bool = true, control: ControlSummary? = nil
    ) -> ListedMachine {
        let configuration = configuration(name, system: system, display: display, ephemeral: ephemeral)
        let status = VirtualMachineStatus(
            id: configuration.id, name: name, hostName: inLibrary ? configuration.hostName : nil, state: state,
            workerProcessIdentifier: state.isFinal ? nil : 4242, control: control)
        return ListedMachine(status: status, configuration: inLibrary ? configuration : nil)
    }

    static func items() -> [LibraryEntry] {
        let agent = ControlSummary(holder: "Claude Code", name: "Claude Code", isPaused: false)
        let machines = [
            machine("Ubuntu", .linux, .running, display: false, control: agent),
            machine("Windows 11", .windows, .stopped),
            machine("macOS for Xcode", .macOS, .suspended),
            machine("Máy ảo của tôi", .linux, .failed),
            machine("ubuntu-run-3f2a91c4", .linux, .running, display: false, ephemeral: true),
            machine("ci-runner", .linux, .running, display: false, inLibrary: false),
        ]
        let request = MachineRequest(
            name: "Fedora", image: "fedora-44", cpuCount: 2, memorySize: 4 * gib, diskSize: 32 * gib)
        let creation = CreationStatus(
            creation: MachineCreation(request: request),
            state: .inProgress(step: .downloading(received: 34 * gib / 100, total: gib), job: nil))
        return LibraryEntry.items(
            from: LibraryListing(machines: machines, creations: [creation]), templates: MachineTemplate.catalog())
    }

    static func macs() -> [RemoteMacsModel.Mac] {
        let agent = ControlSummary(holder: "Codex", name: "Codex", isPaused: false)
        return [
            RemoteMacsModel.Mac(
                id: RemoteDeviceID(), name: "Mac mini", reachable: true,
                machines: [
                    RemoteMachine(id: VirtualMachineID(), name: "build-linux", state: .running, system: .linux),
                    RemoteMachine(
                        id: VirtualMachineID(), name: "win-test", state: .running, system: .windows, control: agent),
                    RemoteMachine(id: VirtualMachineID(), name: "sonoma", state: .stopped, system: .macOS),
                ], problem: nil),
            RemoteMacsModel.Mac(
                id: RemoteDeviceID(), name: "Studio", reachable: false,
                machines: [RemoteMachine(id: VirtualMachineID(), name: "tahoe", state: .stopped, system: .macOS)],
                problem: "It did not answer on the network."),
        ]
    }

    // Move to…'s volumes: the startup volume, a drive and an ExFAT stick no machine can go on (ADR-0159).
    static let volumes = [
        MachineVolume(id: "startup", name: "Macintosh HD", isStartup: true, machines: 3),
        MachineVolume(id: "drive", name: "Samsung T7", canLeaveTheMac: true, machines: 1),
        MachineVolume(
            id: "stick", name: "USB Stick", canLeaveTheMac: true, format: "exfat", refusal: .notAPFS),
    ]

    static func movable(_ system: GuestOperatingSystem) -> LibraryEntry {
        let machine = ListedMachine(
            status: VirtualMachineStatus(id: VirtualMachineID(), name: "mac", state: .stopped),
            configuration: MachineConfiguration(
                name: "mac", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: nil, source: ImageSource(image: RestoreImage.catalogID, version: "27.0.1"),
                account: GuestAccount(user: "ana")),
            bundle: "/Users/ana/Library/Application Support/OSMates/Machines/mac.osmate")
        return LibraryEntry.items(from: LibraryListing(machines: [machine]), templates: [])[0]
    }
}

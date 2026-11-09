import Foundation
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Move to…: a macOS machine with a drive that can leave the Mac, which says what iCloud does there, and an ExFAT stick
// no machine can go on (ADR-0159).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MoveMachineScreenshots {
    let screenshots = Screenshots()

    static let volumes = [
        MachineVolume(id: "startup", name: "Macintosh HD", isStartup: true, machines: 3),
        MachineVolume(id: "drive", name: "Samsung T7", canLeaveTheMac: true, machines: 1),
        MachineVolume(
            id: "stick", name: "USB Stick", canLeaveTheMac: true, format: "exfat", refusal: .notAPFS),
    ]

    static func entry(_ system: GuestOperatingSystem) -> LibraryEntry {
        let machine = ListedMachine(
            status: VirtualMachineStatus(id: VirtualMachineID(), name: "mac", state: .stopped),
            configuration: MachineConfiguration(
                name: "mac", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: nil, source: ImageSource(image: RestoreImage.catalogID, version: "27.0.1"),
                account: GuestAccount(user: "ana")),
            bundle: "/Users/ana/Library/Application Support/OSMates/Machines/mac.osmate")
        return LibraryEntry.items(from: LibraryListing(machines: [machine]), templates: [])[0]
    }

    @Test func moveSheet() async throws {
        for (state, system) in [("macos-to-a-drive", GuestOperatingSystem.macOS), ("linux", .linux)] {
            let sheet = MoveMachineSheet(
                entry: Self.entry(system), volumes: Self.volumes, size: { 41 << 30 }, move: { _ in })
            try expectDrawn(
                await screenshots.shoot(
                    sheet, surface: "move-machine", state: state, size: CGSize(width: 460, height: 360)))
        }
    }

    // Of two drives with one name, the one the machine is on is told by its UUID.
    @Test func theVolumeItIsOnIsToldByItsUUID() {
        var entry = Self.entry(.linux)
        entry.volume = "Samsung T7"
        entry.volumeID = "drive"
        let twin = MachineVolume(id: "twin", name: "Samsung T7")

        #expect(MoveMachineSheet.isCurrent(Self.volumes[1], of: entry))
        #expect(!MoveMachineSheet.isCurrent(twin, of: entry) && MoveMachineSheet.takes(twin, from: entry))
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}

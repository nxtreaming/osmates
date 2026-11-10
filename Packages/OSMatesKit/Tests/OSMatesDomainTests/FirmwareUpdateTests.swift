import Foundation
import Testing

@testable import OSMatesDomain

// The update's refusals, its record and its words (ADR-0172).
@Suite struct FirmwareUpdateTests {
    static func windows(ephemeral: Bool = false) -> MachineConfiguration {
        MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "ana"), isEphemeral: ephemeral)
    }

    @Test func refusesWhatIsNotALibraryWindowsMachine() {
        #expect(FirmwareUpdate.refusal(of: Self.windows()) == nil)
        #expect(FirmwareUpdate.refusal(of: Self.windows(ephemeral: true)) == .temporary)
        var linux = Self.windows()
        linux.operatingSystem = .linux
        #expect(FirmwareUpdate.refusal(of: linux) == .notWindowsOnTheEngine)
    }

    @Test func namesTheRecordOnlyWhenTheFileIsIt() {
        let record = FirmwareRecord(version: "2025.02-8+deb13u1", sha256: "AB" + String(repeating: "0", count: 62))
        #expect(record.sha256.hasPrefix("ab"))
        #expect(FirmwareUpdate.from(record, digest: record.sha256.uppercased()) == record)
        #expect(FirmwareUpdate.from(record, digest: String(repeating: "1", count: 64)) == nil)
        #expect(FirmwareUpdate.from(nil, digest: record.sha256) == nil)
    }

    @Test func aRecordIsAnOptionalKeyOfConfigJSON() throws {
        let machine = Self.windows()
        #expect(!String(decoding: try machine.encoded(), as: UTF8.self).contains("firmware\""))
        var recorded = machine
        recorded.firmware = FirmwareRecord(version: "2025.02-8+deb13u1", sha256: String(repeating: "a", count: 64))
        let read = try MachineConfiguration.decode(try recorded.encoded())
        #expect(read.firmware == recorded.firmware)
        #expect(MachineDetails(read).firmware == recorded.firmware)
    }

    @Test func encodesEachBitLockerStepWithItsLabels() throws {
        let steps: [BitLockerStep] = [
            .suspendedAndResumed, .alreadySuspended(reboots: 2), .notNeeded(.noTPMProtector), .notAsked, .notResumed,
        ]
        #expect(Set(steps.map(\.encodedCase)) == Set(BitLockerStep.EncodedCase.allCases))
        for step in steps {
            let data = try JSONEncoder().encode(step)
            #expect(try JSONDecoder().decode(BitLockerStep.self, from: data) == step)
        }
        #expect(String(decoding: try JSONEncoder().encode(BitLockerStep.notAsked), as: UTF8.self) == #""notAsked""#)
        let reason = String(decoding: try JSONEncoder().encode(BitLockerStep.notNeeded(.noTPMProtector)), as: UTF8.self)
        #expect(reason == #"{"notNeeded":{"reason":"noTpmProtector"}}"#)
    }

    @Test func aSnapshotBeforeAnUpdateIsNamedForTheBuildAndKeptByKeep() throws {
        let origin = SnapshotOrigin.beforeFirmwareUpdate(from: nil, to: "2025.02-8+deb13u2")
        #expect(origin.automaticName == "Before firmware 2025.02-8+deb13u2")
        #expect(origin.isAutomatic)
        let data = try JSONEncoder().encode(origin)
        #expect(try JSONDecoder().decode(SnapshotOrigin.self, from: data) == origin)
        let hardware = MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil)
        let snapshots = (0..<3).map { index in
            SnapshotRecord(
                name: "Before firmware \(index)", createdAt: Date(timeIntervalSince1970: Double(index)),
                includesMemory: false, origin: origin, hardware: hardware)
        }
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        #expect(
            policy.prunable(snapshots, of: .beforeFirmwareUpdate).map(\.name) == [
                "Before firmware 0", "Before firmware 1",
            ])
    }

    @Test func saysWhatTheUpdateDid() {
        let from = FirmwareRecord(version: "2025.02-8+deb13u1", sha256: String(repeating: "a", count: 64))
        let to = FirmwareRecord(version: "2025.02-8+deb13u2", sha256: String(repeating: "b", count: 64))
        let snapshot = SnapshotReference(id: UUID(), name: "Before firmware 2025.02-8+deb13u2")
        let updated = FirmwareUpdateResult(
            machine: "win", from: from, to: to, updated: true, snapshot: snapshot, bitLocker: .suspendedAndResumed)
        #expect(
            updated.text.description
                == "win went from EDK2 2025.02-8+deb13u1 to EDK2 2025.02-8+deb13u2, and BitLocker was suspended for "
                + "one start and resumed on the new firmware. To go back, revert to \"Before firmware "
                + "2025.02-8+deb13u2\" (\(snapshot.id.uuidString)).")
        let unrecorded = FirmwareUpdateResult(machine: "win", from: nil, to: to, updated: true, bitLocker: .notAsked)
        #expect(unrecorded.text.description.hasPrefix("win went from an unrecorded build to EDK2 2025.02-8+deb13u2"))
        let current = FirmwareUpdateResult(machine: "win", from: to, to: to, updated: false)
        #expect(current.text.description == "win has EDK2 2025.02-8+deb13u2 already; nothing changed.")
    }

    // The guest's words in a refusal stay its own piece (ADR-0102).
    @Test func marksTheGuestsWords() {
        let text = FirmwareUpdateProblem.notSuspended("0x80310030").text(machine: "win")
        #expect(text.pieces.contains(.guest("0x80310030")))
        #expect(!FirmwareUpdateProblem.running.text(machine: "win").quotesGuest)
    }
}

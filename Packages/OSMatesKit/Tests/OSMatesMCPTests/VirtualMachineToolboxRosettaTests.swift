import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Testing

// `vm info` and `vm_info` say Rosetta's state while the setting is on, or while a resumed run has otherwise; the JSON
// carries it for every Linux machine on Virtualization.framework (ADR-0134).
@Suite struct VirtualMachineToolboxRosettaTests {
    static func line(_ status: RosettaStatus) -> String? {
        VirtualMachineToolbox.describe(status)?.description
    }

    @Test func saysNothingWhileOff() {
        for availability in RosettaAvailability.allCases {
            #expect(Self.line(RosettaStatus(on: false, availability: availability)) == nil)
            #expect(Self.line(RosettaStatus(on: false, availability: availability, inThisRun: false)) == nil)
        }
    }

    @Test func aStoppedMachineSaysWhatItsNextStartHas() {
        #expect(
            Self.line(RosettaStatus(on: true, availability: .installed))
                == "Rosetta: on, for x86_64 Linux programs from the machine's next start.")
        #expect(
            Self.line(RosettaStatus(on: true, availability: .notInstalled))
                == "Rosetta: on, but Rosetta for Linux isn't installed on this Mac, so the machine starts without it.")
        #expect(
            Self.line(RosettaStatus(on: true, availability: .notSupported))
                == "Rosetta: on, but this Mac doesn't support Rosetta for Linux, so the machine starts without it.")
    }

    @Test func aRunningMachineSaysWhatTheGuestDid() throws {
        let running = RosettaStatus(on: true, availability: .installed, inThisRun: true)
        #expect(Self.line(running) == "Rosetta: on; the guest agent has not set it up yet.")
        var registered = running
        registered.guest = .registered(byGuest: false)
        #expect(Self.line(registered) == "Rosetta: on; the guest runs x86_64 Linux programs through it.")
        registered.guest = .registered(byGuest: true)
        #expect(
            Self.line(registered) == "Rosetta: on; the guest runs x86_64 Linux programs through its own entry for it.")
        var failed = running
        failed.guest = .failed(reason: "no virtiofs")
        let text = try #require(VirtualMachineToolbox.describe(failed))
        #expect(text.description == "Rosetta: on, but the guest did not set it up: no virtiofs.")
        #expect(text.pieces.contains(.guest("no virtiofs")), "the guest's words are a guest piece")
    }

    @Test func aRunWithoutTheShareSaysWhy() {
        #expect(
            Self.line(RosettaStatus(on: true, availability: .notInstalled, inThisRun: false))
                == "Rosetta: on, but this run has none: Rosetta for Linux isn't installed on this Mac.")
        #expect(
            Self.line(RosettaStatus(on: true, availability: .notSupported, inThisRun: false))
                == "Rosetta: on, but this run has none: this Mac doesn't support Rosetta for Linux.")
    }

    // A resume has the share its memory was saved with, whatever the setting says now.
    @Test func aResumedRunThatDiffersFromTheSettingSaysSo() {
        #expect(
            Self.line(RosettaStatus(on: true, availability: .installed, inThisRun: false))
                == "Rosetta: on from the next start; this run resumed without it.")
        #expect(
            Self.line(RosettaStatus(on: false, availability: .installed, inThisRun: true))
                == "Rosetta: off from the next start; this run resumed with it.")
    }

    // A suspended machine resumes with the share its memory was saved with, and only on a Mac that has Rosetta.
    @Test func aSuspendedMachineSaysWhatItsResumeHas() {
        #expect(
            Self.line(RosettaStatus(on: true, availability: .installed, saved: true))
                == "Rosetta: on, for x86_64 Linux programs from the machine's next start.")
        #expect(
            Self.line(RosettaStatus(on: false, availability: .installed, saved: true))
                == "Rosetta: off from the machine's next start from its disk; it resumes with Rosetta.")
        #expect(
            Self.line(RosettaStatus(on: true, availability: .installed, saved: false))
                == "Rosetta: on from the machine's next start from its disk; it resumes without Rosetta.")
        #expect(Self.line(RosettaStatus(on: false, availability: .notInstalled, saved: false)) == nil)
        #expect(
            Self.line(RosettaStatus(on: true, availability: .notInstalled, saved: false))
                == Self.line(RosettaStatus(on: true, availability: .notInstalled)))
        for on in [true, false] {
            #expect(
                Self.line(RosettaStatus(on: on, availability: .notInstalled, saved: true))
                    == "Rosetta: \(on ? "on" : "off"); the saved memory has it, but Rosetta for Linux isn't installed "
                    + "on this Mac, so the machine starts only from its disk.")
            #expect(
                Self.line(RosettaStatus(on: on, availability: .notSupported, saved: true))
                    == "Rosetta: \(on ? "on" : "off"); the saved memory has it, but this Mac doesn't support Rosetta "
                    + "for Linux, so the machine starts only from its disk.")
        }
    }

    @Test func vmInfoShowsTheLineAndTheJSONCarriesIt() throws {
        let machine = MachineConfiguration(
            name: "dev", operatingSystem: .linux, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30,
            network: nil, account: GuestAccount(user: "dat"), rosetta: true)
        let status = VirtualMachineStatus(id: machine.id, name: "dev", state: .stopped)
        let on = MachineInfo(
            status: status, configuration: machine, rosetta: RosettaStatus(on: true, availability: .installed))
        #expect(
            VirtualMachineToolbox.describe(on).description.contains(
                "Rosetta: on, for x86_64 Linux programs from the machine's next start."))
        let off = MachineInfo(
            status: status, configuration: machine, rosetta: RosettaStatus(on: false, availability: .installed))
        #expect(!VirtualMachineToolbox.describe(off).description.contains("Rosetta"))

        let result = try VirtualMachineToolbox.infoResult(off)
        let structured = try #require(result.structuredContent)
        #expect(structured["rosetta"]?["on"] == .bool(false))
    }
}

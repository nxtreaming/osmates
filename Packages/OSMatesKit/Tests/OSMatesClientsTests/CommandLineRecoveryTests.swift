import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: the command line prints the explanation, a line per action, and exits by its kind.
@Suite struct CommandLineRecoveryTests {
    // `vm info`'s line for a machine over its memory budget, with no failure around it (ADR-0149).
    @Test func linesForActions() {
        #expect(
            CommandLineRecovery.actionLines(for: [.shutDown(machine: "win")]) == [
                "To shut down win: osmates vm stop win"
            ])
        #expect(
            CommandLineRecovery.actionLines(for: [.shutDown(machine: "my win")])
                == ["To shut down my win: osmates vm stop 'my win'"])
        #expect(CommandLineRecovery.actionLines(for: []).isEmpty)
    }

    @Test func aThirdMacOSMachineSaysWhichTwoRunAndHowToWait() {
        let lines = CommandLineRecovery.lines(
            for: ServiceError.macOSMachineLimit(
                machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true
            ).explanation)
        #expect(
            lines == [
                "osmates: mac3 cannot start while mac1 and mac2 run: Apple Virtualization runs at most two macOS "
                    + "machines at once.",
                "Shut one of them down, or wait for one to stop.",
                "To start mac3 once a machine that runs stops: osmates vm start mac3 --queue",
            ])
    }

    // Nothing OSMates runs fixes it, so no line says what to run (ADR-0132).
    @Test func aModelThisMacDoesNotRunExitsOneWithNothingToRun() {
        let explanation = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)"
        ).explanation
        let lines = CommandLineRecovery.lines(for: explanation)
        #expect(
            lines == [
                "osmates: mac3 can't start: this Mac doesn't run the Mac hardware model it was installed with. It was "
                    + "installed on macOS 27.2 (26C100), and this Mac runs macOS 27.0.1 (26A434).",
                "Update this Mac in System Settings > General > Software Update.",
            ])
        #expect(!lines.contains { $0.hasPrefix("To ") })
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 1)
    }

    // The printed recovery command must start the machine from its disk (ADR-0134).
    @Test func savedMemoryWithRosettaOnAMacWithoutItPrintsTheStartFromDisk() {
        let explanation = ServiceError.rosettaNeededBySavedMemory(machine: "dev", availability: .notSupported)
            .explanation
        let lines = CommandLineRecovery.lines(for: explanation)
        #expect(
            lines.first
                == "osmates: dev's saved memory has Rosetta, which this Mac doesn't have now: this Mac doesn't support "
                + "Rosetta for Linux.")
        #expect(lines.dropFirst().first == "Start it from its disk.")
        #expect(lines.last?.hasSuffix("osmates vm stop dev --discard && osmates vm start dev") == true)
    }

    // It ends by itself, so nothing is offered and a script tries again (ADR-0109).
    @Test func aPauseForTheMacsSleepIsTemporaryWithNoAction() {
        let explanation = ServiceError.machinePaused(
            VirtualMachineID(), PauseReason.hostAsleep.description, reason: .hostAsleep
        ).explanation
        #expect(explanation.kind == .temporary && explanation.actions.isEmpty)
        #expect(explanation.suggestion == "It continues by itself once the Mac is awake; try again then.")
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 75)
    }

    @Test func aNetworkThatDidNotStartOffersAStartWithoutIt() {
        let problem = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))
        let lines = CommandLineRecovery.lines(for: ServiceError.networkUnavailable(machine: "dev", problem).explanation)
        #expect(lines.first?.hasPrefix("osmates: The network could not start:") == true)
        #expect(lines.last == "To start dev once without its network: osmates vm start dev --no-network")
        #expect(lines.filter { $0.hasPrefix("To ") }.count == 1)
    }

    @Test func aWrongWindowsFileOffersMicrosoftsPageAndAnotherFile() {
        let lines = CommandLineRecovery.lines(
            for: ServiceError.installationMediaRefused(creation: "win", file: "win.iso", .notUDF).explanation)
        #expect(
            Array(lines.suffix(2)) == [
                "To download Windows 11 for Arm from Microsoft: https://www.microsoft.com/software-download/windows11arm64",
                "To resume creating win with an ISO image: osmates vm create win --resume --iso <file>",
            ])
    }

    @Test func aSuspendedMachineOffersAStartAndAStartFromTheDisk() {
        let lines = CommandLineRecovery.lines(for: ServiceError.machineSuspended("debian").explanation)
        #expect(
            Array(lines.suffix(2)) == [
                "To start debian: osmates vm start debian",
                "To start debian from its disk, discarding its saved memory: osmates vm stop debian --discard && "
                    + "osmates vm start debian",
            ])
    }

    // ADR-0237: the next step is the start in Recovery from the disk, which discards the saved memory first.
    @Test func aSuspendedMachineStartsInRecoveryFromItsDisk() {
        let explanation = ServiceError.recoveryRefused(machine: "mac", .suspended).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: mac is suspended, with its memory saved, and only a shut-down machine starts in macOS "
                    + "Recovery.",
                "Start it in macOS Recovery from its disk, which discards the saved memory.",
                "To start mac in macOS Recovery, discarding its saved memory: osmates vm stop mac --discard && "
                    + "osmates vm start mac --recovery",
            ])
        #expect(CommandLineRecovery.render(.explained(explanation), json: false).status == 1)
    }

    // ADR-0102: the command line is the person's, so the guest's words are escaped and cut, not marked.
    @Test func theGuestsWordsAreEscapedInTheProblem() {
        let lines = CommandLineRecovery.lines(
            for: ServiceError.guestScreenLocked(machine: "win", user: "al\u{1b}]52;c;x\u{7}ice").explanation)
        #expect(
            lines.first
                == "osmates: win's screen is locked with al\\u{1b}]52;c;x\\u{7}ice signed in, and the guest refuses "
                + "the request until it is unlocked.")
        #expect(lines.last == "To sign in to win: osmates vm sign-in win --locked")
        #expect(!lines.joined().contains("<"))
    }

    // A frame the display left exits 65, as other input the request cannot use (ADR-0108).
    @Test func anOutdatedFrameOffersAScreenshot() {
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)
        let explanation = ServiceError.frameOutdated(
            machine: "dev", frame: frame, width: 1920, height: 1200, isResizing: true
        ).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: dev's display is changing size, so points read from frame 5e0c9b21-1287 may land elsewhere.",
                "Take a new screenshot and read the coordinates from it.",
                "To see what dev's display shows now: osmates vm screenshot dev",
            ])
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 65)
    }

    @Test func exitsSeventyFiveToTryAgainSixtyFiveForAnotherFileAndOneOtherwise() {
        #expect(CommandLineRecovery.exitStatus(for: .temporary) == 75)
        #expect(CommandLineRecovery.exitStatus(for: .wrongInput) == 65)
        #expect(CommandLineRecovery.exitStatus(for: .failed) == 1)
    }

    @Test func everyActionHasACommandAndQuotesANameAShellSplits() {
        for action in RecoveryActionSamples.all {
            #expect(CommandLineRecovery.command(for: action) != nil, "\(action)")
        }
        #expect(CommandLineRecovery.command(for: .delete(name: "a b")) == "osmates vm delete 'a b'")
    }

    // ADR-0152: a disc the guest keeps exits 75 with the same command forced.
    @Test func aHeldDiscExitsSeventyFiveWithItsForcedCommand() {
        let eject = ServiceError.discHeldByGuest(
            machine: "win", disc: "osmdisc1.iso", system: .windows, change: .eject(drive: 1, force: false)
        ).explanation
        #expect(CommandLineRecovery.exitStatus(for: eject.kind) == 75)
        #expect(
            CommandLineRecovery.actionLines(for: eject).last
                == "To eject the disc from win anyway: osmates vm disc eject win --force")
        let change = RecoveryAction.changeDiscAnyway(
            machine: "deb", .insert(URL(filePath: "/Users/me/my disc.iso"), drive: 2, force: true))
        #expect(
            CommandLineRecovery.command(for: change)
                == "osmates vm disc insert deb '/Users/me/my disc.iso' --drive 2 --force")
        let refused = ServiceError.discUnavailable(disc: "x.iso", reason: .otherVolume).explanation
        #expect(CommandLineRecovery.exitStatus(for: refused.kind) == 65)
        #expect(
            CommandLineRecovery.exitStatus(
                for: ServiceError.discNotNow(machine: "deb", .atStart).explanation.kind) == 75)
    }

    // ADR-0160 point 4: a machine that keeps its limit for its credentials prints each one's revoke.
    @Test func openAccessWithCredentialsPrintsEachRevoke() {
        let failure = CommandLineFailure.withSteps(
            ServiceError.openAccessWithCredentials(machine: "my dev", credentials: ["gh", "npm"]).explanation,
            steps: CommandLineRecovery.steps(
                for: .openAccessWithCredentials(machine: "my dev", credentials: ["gh", "npm"])))
        let (lines, status) = CommandLineRecovery.render(failure, json: false)
        #expect(
            lines == [
                "osmates: my dev has credentials granted (gh and npm). With Open network access on Apple "
                    + "Virtualization, its connections wouldn't pass through OSMates and the credentials would stop "
                    + "working.",
                "Revoke them in the machine's Settings > Agents first, then set Open.",
                "To revoke gh: osmates credential revoke gh 'my dev'",
                "To revoke npm: osmates credential revoke npm 'my dev'",
            ])
        #expect(status == 65)
        #expect(CommandLineRecovery.steps(for: .credentialsStillGranted(machine: "dev")).isEmpty)
    }

    // ADR-0204: a machine whose disk has no boot loader names the ISO it lacks and the command that puts one in.
    @Test func nothingToStartFromSaysWhyAndHowToInsertAnISO() {
        let lost = ServiceError.nothingToStartFrom(
            machine: "ubuntu", disc: "ubuntu-26.04.1-desktop-arm64.iso", reason: .missing)
        #expect(
            CommandLineRecovery.lines(for: lost.explanation) == [
                "osmates: ubuntu has nothing to start from: its disk has no boot loader, and the disc in its drive did "
                    + "not open. ubuntu-26.04.1-desktop-arm64.iso is not there any more.",
                "Put it back, or insert another ISO to install from, then start it.",
                "To insert an ISO into ubuntu's disc drive: osmates vm disc insert ubuntu <iso>",
            ])
        #expect(CommandLineRecovery.exitStatus(for: lost.explanation.kind) == 65)
        let empty = ServiceError.nothingToStartFrom(
            machine: "ubuntu", disc: "ubuntu-26.04.1-desktop-arm64.iso", reason: nil)
        #expect(
            CommandLineRecovery.lines(for: empty.explanation) == [
                "osmates: ubuntu has nothing to start from: its disk has no boot loader and its disc drive is empty.",
                "Insert ubuntu-26.04.1-desktop-arm64.iso, which it was made from, or another ISO to install from, then "
                    + "start it.",
                "To insert an ISO into ubuntu's disc drive: osmates vm disc insert ubuntu <iso>",
            ])
    }
}

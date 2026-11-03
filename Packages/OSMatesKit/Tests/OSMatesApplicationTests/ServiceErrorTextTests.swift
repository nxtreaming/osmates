import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The errors whose reason may be the guest agent's keep it as one guest piece, and their remedy outside (ADR-0102).
@Suite struct ServiceErrorTextTests {
    // Each case, with the guest's words in it and its explanation's sentence (ADR-0104).
    static let quoting: [(ServiceError, String, String)] = [
        (.controlFailed("r"), "r", "The worker could not carry out the request: r"),
        (.guestAgentUnavailable("r"), "r", "The guest agent is unavailable: r"),
        (.guestRequestFailed("r"), "r", "The guest agent could not carry out the request: r"),
        (.guestAgentBusy("r"), "r", "The guest agent is busy: r"),
        (
            .noSuchGuestProcess("p1"), "p1",
            "The guest has no process p1; it ended and was released, or the guest restarted."
        ),
        (.guestFeatureUnavailable("r"), "r", "The guest cannot do that: r"),
        (
            .guestNotSignedIn(machine: nil, atScreen: "dat", reason: "r"), "dat",
            "Another account than the one the program names is signed in at the guest's screen: dat. Name the "
                + "account signed in, or sign in as the program's at the machine's window."
        ),
        (
            .guestNotSignedIn(machine: "win", atScreen: nil, reason: "r"), "r",
            "Nobody is signed in at win's screen (the guest agent said r). Sign in first."
        ),
        (
            .guestScreenLocked(machine: nil, user: "dat"), "dat",
            "The guest's screen is locked with dat signed in, and the guest refuses the request until it is "
                + "unlocked. Sign in to unlock it."
        ),
        (
            .guestPromptShows(machine: nil, user: "dat"), "dat",
            "A User Account Control prompt shows at the guest's screen, which no program of the signed-in "
                + "account, dat, can read. Answer it at the machine's window, or with keys."
        ),
        (
            .staleElement(ref: "kqzxw3", reason: "r"), "r",
            "Element kqzxw3 is no longer in the guest's accessibility tree: r. Read the elements again."
        ),
        (.guestProcessLost("r"), "r", "r"),
        (.guestConnectFailed(.refused, "r"), "r", "The guest agent could not connect (refused): r"),
        (
            .noSuchGuestTunnel("r"), "r",
            "The guest agent no longer holds the tunnel and says r: it or the guest restarted, or its memory was "
                + "restored."
        ),
        (.workspaceRefused("r"), "r", "r"),
        (.forwardUnavailable("r"), "r", "r"),
        (
            .guestAgentSilent(
                GuestSilence(
                    agentSilentFor: .seconds(41), quietFor: .seconds(41), answeredSinceStart: true, problem: "r")),
            "r", "The guest agent has not answered for 41 seconds. The last connection to the agent failed: r."
        ),
    ]

    @Test func theCasesThatQuoteTheAgentHoldOneGuestPiece() {
        for (error, reason, golden) in Self.quoting {
            let guests = error.text.pieces.filter { if case .guest = $0 { true } else { false } }
            #expect(guests == [.guest(reason)], "\(error)")
            #expect(error.description == golden, "\(error)")
        }
        let remedy = ServiceError.guestScreenLocked(machine: nil, user: "dat").text.pieces.last
        #expect(
            remedy
                == .host(" signed in, and the guest refuses the request until it is unlocked. Sign in to unlock it."))
    }

    // `vm sign-in` refuses a Linux guest, so its words say what a person does instead (ADR-0146).
    @Test func aLinuxLoginScreenSaysToRestart() {
        let greeter = ServiceError.guestNotSignedIn(
            machine: "deb", atScreen: nil, system: .linux, loginScreen: true
        ).explanation
        #expect(greeter.problem == "Nobody is signed in at deb's screen.")
        #expect(greeter.suggestion == "Restart the machine: its desktop signs in by itself when it starts.")
        #expect((greeter.kind, greeter.actions) == (.failed, []))
        let windows = ServiceError.guestNotSignedIn(machine: "win", atScreen: nil, system: .windows).explanation
        #expect(windows.suggestion == "Sign in first.")
        #expect(windows.actions == [.signIn(machine: "win", locked: false)])
    }

    // Nobody yet at a Linux screen whose display manager is on is most often the seconds before the autologin.
    @Test func aLinuxDesktopBeforeItsAutologinSaysToTryAgain() {
        let nobody = ServiceError.guestNotSignedIn(machine: "deb", atScreen: nil, system: .linux).explanation
        #expect(nobody.problem == "Nobody is signed in at deb's screen.")
        #expect(
            nobody.suggestion
                == "Try again in a few seconds: its desktop signs in by itself once the machine has started. "
                + "Restart the machine if nobody signs in.")
        #expect((nobody.kind, nobody.actions) == (.temporary, []))
    }

    @Test func aLockedLinuxDesktopSaysToUnlockAtTheWindow() {
        let locked = ServiceError.guestScreenLocked(machine: "deb", user: "dat", system: .linux).explanation
        #expect(
            locked.problem
                == "deb's screen is locked with \(guest: "dat") signed in, and the guest refuses the request until it "
                + "is unlocked.")
        #expect(locked.suggestion == "Unlock it at the machine's window.")
        #expect(locked.actions.isEmpty)
        let mac = ServiceError.guestScreenLocked(machine: "mac", user: "dat", system: .macOS).explanation
        #expect(mac.suggestion == "Sign in to unlock it.")
        #expect(mac.actions == [.signIn(machine: "mac", locked: true)])
    }

    @Test func otherCasesAreOSMatesWords() {
        for error: ServiceError in [
            .noSuchMachine("dev"), .guestNotSignedIn(machine: nil, atScreen: nil), .guestInputClosed,
            .noSuchJob("job-1"), .invalidInput("x"),
        ] {
            #expect(!error.text.quotesGuest, "\(error)")
            #expect(error.text.description == error.description)
        }
    }

    // The workspace's and the tree's errors mark only what the guest sent; the rest is OSMates' check.
    @Test func domainErrorsMarkWhatTheGuestSent() {
        let cases: [(any HostTextConvertible & CustomStringConvertible, String?)] = [
            (AccessibilityError.invalidTree("osmcanary"), "osmcanary"),
            (AccessibilityError.invalidRequest("a limit"), nil),
            (WorkspaceError.invalidPath("osmcanary"), "osmcanary"),
            (WorkspaceError.brokenStream("osmcanary"), "osmcanary"),
            (WorkspaceError.invalidFolder("/Users/dat/work"), nil),
            (WorkspaceError.invalidGuestPath("work"), nil),
        ]
        for (error, guest) in cases {
            let guests = error.text.pieces.filter { if case .guest = $0 { true } else { false } }
            #expect(guests == (guest.map { [HostText.Piece.guest($0)] } ?? []), "\(error)")
            #expect(error.description == error.text.description)
        }
        #expect(
            WorkspaceError.invalidPath("a\u{1B}b").description
                == "The guest named a\\u{1b}b in the workspace, which is not a relative path inside it.")
    }

    // A HostError's words are OSMates' own, whatever value it names.
    @Test func hostErrorsQuoteNoGuest() {
        let errors: [any HostError] = [
            InputError.unsupportedClickCount(4), GuestRequestError.noProgram, SnapshotError.invalidName(" "),
            PortForwardError.privilegedPort(80), SharedFolderError.invalidName("osmcanary"),
            DisplayError.unsupportedScale(3), MachineConfigurationError.invalidName("osmcanary"),
            NetworkSpecError.emptyName, ProcessorModelError.unknownClockSpeed, SnapshotPolicyError.keepOutOfRange(0),
            ShortcutProfileError.notOnMacOS, LeaseError.notHeld(VirtualMachineID()),
            AgentAccessError.unknownScope("osmcanary"), AgentOperationError.personOnly("a share"),
            VirtualMachineSpecError.emptyName, ResourceLimitsError.cpuCount(99, allowed: 1...8),
            ClipboardError.malformed("a digest is not SHA-256"), ClipboardError.notAWindowsName("a:b"),
        ]
        for error in errors {
            #expect(!error.text.quotesGuest && error.text.description == error.description, "\(error)")
        }
    }

    // ADR-0132: the suggestion follows the Mac's macOS at the installation and now.
    @Test func aModelThisMacDoesNotRunIsWordedByTheVersions() {
        let problem = "mac3 can't start: this Mac doesn't run the Mac hardware model it was installed with."
        let older = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)")
        #expect(
            older.description
                == "\(problem) It was installed on macOS 27.2 (26C100), and this Mac runs macOS 27.0.1 (26A434). "
                + "Update this Mac in System Settings > General > Software Update.")
        let newer = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.0.1 (26A434)", runningOn: "27.10 (26K10)")
        #expect(
            newer.description
                == "\(problem) It was installed on macOS 27.0.1 (26A434), and this Mac runs macOS 27.10 (26K10). "
                + "Start mac3 on the Mac it was installed on, or make a new macOS machine here.")
        let unknown = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: nil, runningOn: "27.0.1 (26A434)")
        #expect(
            unknown.description
                == "\(problem) Update this Mac in System Settings > General > Software Update. If it's up to date, "
                + "start mac3 on the Mac it was installed on, or make a new macOS machine here.")
        #expect(!older.text.quotesGuest && !newer.text.quotesGuest && !unknown.text.quotesGuest)
    }

    // The versions compare as numbers, and the builds not at all: 27.9 is older than 27.10, and a newer build of one
    // version is no newer Mac.
    @Test func aModelThisMacDoesNotRunComparesVersionsAsNumbersWithoutBuilds() {
        let update = "Update this Mac in System Settings > General > Software Update."
        let elsewhere = "Start mac3 on the Mac it was installed on, or make a new macOS machine here."
        let tenth = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.10 (26K10)", runningOn: "27.9 (26J20)")
        #expect(tenth.explanation.suggestion == update)
        let build = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.0.1 (26A440)", runningOn: "27.0.1 (26A434)")
        #expect(
            build.explanation.problem.description.hasSuffix(
                "It was installed on macOS 27.0.1 (26A440), and this Mac runs macOS 27.0.1 (26A434)."))
        #expect(build.explanation.suggestion == elsewhere)
    }

    @Test func anyErrorHasItsOrigin() {
        let failure = ServiceFailure(explanation: Explanation(problem: "The agent said \(guest: "no")"))
        #expect(ServiceError.text(of: failure) == failure.text)
        #expect(!ServiceError.text(of: CancellationError()).quotesGuest)
        #expect(!ServiceError.text(of: SnapshotError.invalidName(" ")).quotesGuest)
        let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "osmcanary"))
        #expect(ServiceError.text(of: decoding).pieces == [.guest(String(describing: decoding))])
    }

    @Test func aStoppedMachineSaysHowToStartIt() {
        let explanation = ServiceError.machineNotRunning("dev").explanation
        #expect(explanation.text.description == "dev is not running. Start it first.")
        #expect(explanation.actions == [.start(machine: "dev", withoutNetwork: false, queue: false)])
        #expect(explanation.kind == .failed)
    }

    @Test func aCancelledJobAndAnUnreachableServiceFail() {
        let job = JobID()
        #expect(ServiceError.jobCancelled(job).explanation.text.description == "Job \(job) was cancelled.")
        let unreachable = ServiceError.serviceUnreachable("Couldn't communicate with a helper application.")
        #expect(unreachable.explanation.kind == .failed && unreachable.explanation.actions.isEmpty)
        #expect(unreachable.explanation.problem.quotesGuest, "the transport's words are of unknown origin")
    }

    // Only the person turns a machine's microphone off; the refusal stays until the run that records ends, and a
    // suspended machine's until its memory is discarded (ADR-0144).
    @Test func controlRefusedForMicrophoneSaysWhoCanChangeIt() {
        let explanation = ServiceError.controlRefusedForMicrophone(machine: "mac").explanation

        #expect(explanation.code == "controlRefusedForMicrophone" && explanation.kind == .failed)
        #expect(
            explanation.problem.description
                == "“mac” records from the Mac's microphone in this run, or in the run its saved memory resumes, so "
                + "no agent may drive it.")
        #expect(
            explanation.suggestion
                == "Ask the person to turn its microphone off, then restart it, or start it from its disk if it is "
                + "suspended; reading the screen, files and events still works.")
        #expect(ServiceErrorSamples.isAgentSessionOnly(.controlRefusedForMicrophone(machine: "mac")))
    }

    // An adapter's error that stands for a service error is explained as that case.
    @Test func aConvertibleErrorIsExplainedAsItsCase() {
        struct Unreachable: ServiceErrorConvertible {
            var serviceError: ServiceError? { .serviceUnreachable("refused") }
        }
        struct Other: ServiceErrorConvertible {
            var serviceError: ServiceError? { nil }
        }
        #expect(Explanation(Unreachable()).code == "serviceUnreachable")
        #expect(Explanation(Other()).code == nil)
    }
}

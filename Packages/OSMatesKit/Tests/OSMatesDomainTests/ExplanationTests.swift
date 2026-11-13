import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: one explanation, whose words and actions every surface renders.
@Suite struct ExplanationTests {
    @Test func describesTheProblemAndTheSuggestionWithTheGuestsWordsEscaped() {
        let explanation = Explanation(
            code: "guestScreenLocked", problem: "win's screen is locked with \(guest: "alice\u{1b}[2J\n") signed in.",
            suggestion: "Sign in to unlock it.", actions: [.signIn(machine: "win", locked: true)], kind: .failed)
        #expect(
            explanation.description
                == "win's screen is locked with alice\\u{1b}[2J\\n signed in. Sign in to unlock it.")
        #expect(Explanation(problem: "Gone.").description == "Gone.")
    }

    // ADR-0102: what the guest said stays a piece apart, across processes too.
    @Test func keepsTheGuestsWordsAPiece() throws {
        let explanation = Explanation(problem: "The guest cannot do that: \(guest: "no")", suggestion: "Try another.")
        #expect(explanation.text.pieces == [.host("The guest cannot do that: "), .guest("no"), .host(" Try another.")])
        #expect(try JSONDecoder().decode(Explanation.self, from: JSONEncoder().encode(explanation)) == explanation)
    }

    @Test func keepsTwoActionsAtMost() {
        let explanation = Explanation(
            problem: "p", actions: [.listImages, .openPage(.windowsArm64Download), .delete(name: "x")])
        #expect(explanation.actions == [.listImages, .openPage(.windowsArm64Download)])
    }

    @Test func roundTripsEveryActionThroughJSON() throws {
        for action in RecoveryActionSamples.all + RecoveryActionSamples.variants {
            #expect(try JSONDecoder().decode(RecoveryAction.self, from: JSONEncoder().encode(action)) == action)
        }
        #expect(Set(RecoveryActionSamples.all.map(\.kind)) == Set(RecoveryAction.Kind.allCases))
    }

    @Test func onlyAStartFromTheDiskAndADeleteDiscardSomething() {
        for action in RecoveryActionSamples.all {
            let discards = action.kind == .startFromDisk || action.kind == .delete
            #expect(action.isDestructive == discards, "\(action)")
            #expect((action.discards != nil) == discards)
        }
    }

    // ADR-0152: a forced eject throws nothing away.
    @Test func changingADiscAnywayIsNotDestructive() {
        let eject = RecoveryAction.changeDiscAnyway(machine: "win", .eject(drive: 1, force: true))
        let change = RecoveryAction.changeDiscAnyway(
            machine: "win", .insert(URL(filePath: "/Users/me/x.iso"), drive: 1, force: true))
        #expect(!eject.isDestructive && eject.discards == nil)
        #expect(eject.purpose == "eject the disc from win anyway")
        #expect(change.purpose == "change the disc in win anyway")
        #expect(change.machineName == "win")
    }

    @Test func namesEachPurposeAndTheMachineItActsOn() {
        #expect(
            RecoveryAction.start(machine: "mac3", withoutNetwork: false, queue: true).purpose
                == "start mac3 once a machine that runs stops")
        #expect(
            RecoveryAction.start(machine: "dev", withoutNetwork: true, queue: false).purpose
                == "start dev once without its network")
        #expect(
            RecoveryAction.resumeCreation(name: "win", file: .iso).purpose == "resume creating win with an ISO image")
        #expect(RecoveryAction.signIn(machine: "win", locked: true).purpose == "sign in to win")
        #expect(RecoveryAction.signIn(machine: "win", locked: false).machineName == "win")
        #expect(RecoveryAction.openPage(.windowsArm64Download).machineName == nil)
        #expect(
            OSMatesLink.windowsArm64Download.url.absoluteString
                == "https://www.microsoft.com/software-download/windows11arm64")
    }
}

@Suite struct MacOSSlotsTests {
    @Test func aMacOSMachineHoldsAPlaceFromItsLaunchUntilItsWorkerLetsGo() {
        for state in [VirtualMachineState.starting, .running, .paused, .stopping] {
            #expect(MacOSSlots.holdsOne(isMacOS: true, state: state, endingWorkerRuns: false))
        }
        #expect(MacOSSlots.holdsOne(isMacOS: true, state: .failed, endingWorkerRuns: true))
        for state in [VirtualMachineState.stopped, .failed, .suspended] {
            #expect(!MacOSSlots.holdsOne(isMacOS: true, state: state, endingWorkerRuns: false))
        }
        #expect(!MacOSSlots.holdsOne(isMacOS: false, state: .running, endingWorkerRuns: true))
        #expect(MacOSSlots.count == 2)
    }

    @Test func aWaitNamesTheMachinesItWaitsForAndItsPlace() {
        let first = StartWait(running: ["mac1", "mac2"], place: 1)
        #expect(
            first.description
                == "Waiting for mac1 or mac2 to stop: Virtualization.framework runs at most two macOS machines at once")
        #expect(first.summary == "waiting for mac1 or mac2 to stop")
        let second = StartWait(running: ["mac1"], place: 2)
        #expect(second.description.hasPrefix("Waiting for mac1 to stop:"))
        #expect(second.description.hasSuffix(", second in line"))
        #expect(StartWait(running: [], place: 1).summary == "waiting for a macOS machine to stop")
    }

    // Every machine holds the edition's place as a macOS machine holds the framework's (ADR-0164).
    @Test func anyMachineHoldsAPlaceTheEditionCounts() {
        for state in [VirtualMachineState.starting, .running, .paused, .stopping] {
            #expect(MachinePlaces.holdsOne(state: state, endingWorkerRuns: false))
        }
        #expect(MachinePlaces.holdsOne(state: .failed, endingWorkerRuns: true))
        for state in [VirtualMachineState.stopped, .failed, .suspended] {
            #expect(!MachinePlaces.holdsOne(state: state, endingWorkerRuns: false))
        }
    }

    @Test func aWaitForTheEditionNamesFreesTwoMachines() {
        let wait = StartWait(limit: .edition, running: ["dev1", "dev2"], place: 1)
        #expect(wait.description == "Waiting for dev1 or dev2 to stop: OSMates Free runs two machines at once")
        #expect(
            StartWait(limit: .edition, running: [], place: 3).summary == "waiting for a machine to stop, third in line")
    }
}

@Suite struct WindowsMediaTests {
    @Test func eachRefusalNamesTheFileAndOffersMicrosoftsPageAndAnotherFile() {
        let problems: [WindowsMediaProblem] = [.notUDF, .missingSetupFile("sources/boot.wim"), .setupDidNotStart("")]
        for problem in problems {
            let explanation = problem.explanation(file: "win.iso", creation: "win")
            #expect(explanation.problem.description.contains("win.iso"))
            #expect(explanation.kind == .wrongInput)
            #expect(
                explanation.actions == [.openPage(.windowsArm64Download), .resumeCreation(name: "win", file: .iso)])
            #expect(explanation.suggestion?.contains("Arm64") == true)
        }
        #expect(
            WindowsMediaProblem.notUDF.explanation(file: "win.iso", creation: "win").problem.description.contains(
                "is not Microsoft's ISO image"))
        #expect(
            WindowsMediaProblem.missingSetupFile("sources/boot.wim").explanation(file: "w.iso", creation: "w").problem
                .description.contains("has no sources/boot.wim"))
    }

    // A file opened with OSMates takes Windows' form unless the media has no Windows Setup at all (ADR-0122).
    @Test func holdsWindows() {
        #expect(!WindowsMediaProblem.notUDF.holdsWindows && !WindowsMediaProblem.noWindowsImage.holdsWindows)
        let windows: [WindowsMediaProblem] = [
            .damagedVolume(.partitionMap), .splitImage, .unreadableImageList(.header),
            .architecture(9, evaluation: false), .architecture(9, evaluation: true), .build(22631), .noClientEdition,
            .windowsServer(9, evaluation: true), .windowsServer(12, evaluation: false),
            .lacksEdition("Professional", language: "en-US"), .missingSetupFile("efi/boot/bootaa64.efi"),
            .setupDidNotStart(""),
        ]
        for problem in windows {
            #expect(problem.holdsWindows, "\(problem)")
        }
    }

    // Windows Server is named as itself, with Microsoft's x64 only or the wait for Arm, and Windows 11's page
    // (ADR-0207).
    @Test func windowsServerSaysWhatMicrosoftPublishes() {
        func problem(_ server: WindowsMediaProblem) -> String {
            server.explanation(file: "server.iso", creation: nil).problem.description
        }
        #expect(
            problem(.windowsServer(9, evaluation: true))
                == "server.iso is Windows Server's evaluation for x64 PCs. Microsoft publishes Windows Server for x64 "
                + "only, and a Mac runs Windows for Arm.")
        #expect(problem(.windowsServer(9, evaluation: false)).hasPrefix("server.iso is Windows Server for x64 PCs."))
        #expect(
            problem(.windowsServer(12, evaluation: false))
                == "server.iso is Windows Server for Arm. OSMates installs Windows Server once Microsoft publishes it "
                + "for Arm, and Windows 11 until then.")
        let explanation = WindowsMediaProblem.windowsServer(12, evaluation: false).explanation(
            file: "server.iso", creation: nil)
        #expect(explanation.actions == [.openPage(.windowsArm64Download)] && explanation.kind == .wrongInput)
    }

    @Test func aSetupThatDidNotStartKeepsTheFirmwaresStatus() {
        let explanation = WindowsMediaProblem.setupDidNotStart("Not Found").explanation(
            file: "Win11_x64.iso", creation: "win")
        #expect(
            explanation.problem.description
                == "The firmware could not start Windows Setup from Win11_x64.iso (Not Found). An ISO for x64 PCs "
                + "fails this way.")
    }
}

@Suite struct RestoreImageProblemTests {
    @Test func eachRefusalNamesTheFileAndOffersAnotherIPSW() {
        let problems: [RestoreImageProblem] = [
            .unsupported(build: "26A428"), .unreadable(code: 10005), .needsHostUpdate,
        ]
        for problem in problems {
            let explanation = problem.explanation(file: "UniversalMac.ipsw", creation: "mac")
            #expect(explanation.problem.description.contains("UniversalMac.ipsw"))
            #expect(explanation.kind == .wrongInput)
            #expect(explanation.actions == [.resumeCreation(name: "mac", file: .ipsw)])
        }
        #expect(
            RestoreImageProblem.unsupported(build: "26A428").explanation(file: "a.ipsw", creation: "m").problem
                == "This Mac cannot run macOS 26A428 from a.ipsw.")
        #expect(
            RestoreImageProblem.unreadable(code: 10004).explanation(file: "a.ipsw", creation: "m").problem
                .description.contains("(10004)"))
    }

    @Test func vzErrorsCodesForARestoreImageAreProblems() {
        #expect(RestoreImageProblem(frameworkCode: 10004) == .unreadable(code: 10004))
        #expect(RestoreImageProblem(frameworkCode: 10005) == .unreadable(code: 10005))
        #expect(RestoreImageProblem(frameworkCode: 10006) == .needsHostUpdate)
        #expect(RestoreImageProblem(frameworkCode: 12) == nil)
    }

    // VZError.h: "the installation requires a software update in order to complete".
    @Test func anUpdateOfTheMacIsWhatTheInstallationNeeds() {
        let explanation = RestoreImageProblem.needsHostUpdate.explanation(file: "a.ipsw", creation: "m")
        #expect(explanation.problem == "Installing macOS from a.ipsw needs a software update of this Mac first.")
        #expect(explanation.suggestion?.contains("Software Update") == true)
    }
}

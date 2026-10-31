import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CommandLineModelTests {
    let recorder = CommandLineRecorder()
    let service = ServiceIdentity(
        build: AppBuild(version: "0.4.0", signature: "bb"), application: "/Applications/Other/OSMates.app",
        processIdentifier: 512, phase: .serving)

    func model(situation: UpdateSituation = .current) async -> CommandLineModel {
        let model = CommandLineModel(setup: recorder.setup, situation: { situation })
        await model.refresh()
        return model
    }

    @Test func shapeAndWordsForEachState() async {
        var model = await model()
        #expect(model.shape == .switches)
        #expect(model.linkNote == .off)
        #expect(model.canChangeLink && !model.isLinked && model.showsPathSwitch)

        recorder.update { $0.personal = .thisApp }
        await model.refresh()
        #expect(model.linkNote == .on && model.isLinked)
        #expect(model.asksForThePath, "a link alone needs the PATH switch")
        recorder.update { $0.pathLines = .on }
        await model.refresh()
        #expect(!model.asksForThePath)

        recorder.update { $0.personal = .anotherCopy(app: "/Users/dat/Downloads/OSMates.app", version: "0.3.0") }
        await model.refresh()
        #expect(model.linkNote == .anotherCopy(app: "~/Downloads/OSMates.app", version: "0.3.0"), "in the setup's home")
        #expect(!model.isLinked && model.canChangeLink)
        recorder.update { $0.personal = .anotherCopy(app: "/Volumes/Old/OSMates.app", version: nil) }
        await model.refresh()
        #expect(model.linkNote == .goneCopy(app: "/Volumes/Old/OSMates.app"))

        recorder.update { $0.personal = .notOurs }
        await model.refresh()
        #expect(model.linkNote == .notOurs && !model.canChangeLink)

        recorder.update {
            $0.personal = .none
            $0.readOnly = true
        }
        model = await self.model()
        #expect(model.linkNote == .readOnly && !model.canChangeLink)
    }

    @Test func linkSwitchWritesOnlyTheLink() async {
        let model = await model()

        await model.setLinked(true)

        #expect(recorder.writes == ["link"])
        #expect(model.isLinked && !model.isPathOn)
    }

    @Test func linkOffKeepsTheLines() async {
        recorder.update {
            $0.personal = .thisApp
            $0.pathLines = .on
        }
        let model = await model()

        await model.setLinked(false)

        #expect(recorder.writes == ["unlink"])
        #expect(!model.isLinked && model.isPathOn)
    }

    @Test func pathSwitchWritesOnlyTheLines() async {
        let model = await model()

        await model.setPathOn(true)
        #expect(model.isPathOn && !model.isLinked)
        await model.setPathOn(false)

        #expect(recorder.writes == ["addPath", "removePath"])
        #expect(!model.isPathOn)
    }

    @Test func otherCommandsAreNamedUnderThePathSwitch() async {
        recorder.update {
            $0.pathLines = .on
            $0.otherCommands = ["claude", "uv"]
        }
        let model = await model()

        #expect(model.state.otherCommands == ["claude", "uv"])
        #expect(model.showsPathSwitch)
    }

    @Test func aFileThatCannotBeWrittenShowsItsLines() async {
        let readOnly = CommandLineSetup.ReadOnlyFile(file: "~/.zprofile", lines: "# OSMates: x\ncase ...")
        recorder.update { $0.failure = readOnly }
        let model = await model()

        await model.setPathOn(true)

        #expect(model.handLines == readOnly)
        #expect(model.failure == nil && !model.isPathOn)
        recorder.update { $0.failure = nil }
        await model.setPathOn(true)
        #expect(model.handLines == nil && model.isPathOn)
    }

    @Test func turningOnRelinksAnotherCopy() async {
        recorder.update { $0.personal = .anotherCopy(app: "/Users/dat/Downloads/OSMates.app", version: "0.3.0") }
        let model = await model()

        await model.setLinked(true)

        #expect(recorder.writes == ["link"])
        #expect(model.linkNote == .on)
    }

    @Test func serviceElsewhereDisablesTheLinkWithItsWords() async {
        let model = await model(situation: .otherCopy(service))

        #expect(model.linkNote == .serviceElsewhere(version: "0.4.0", app: "/Applications/Other/OSMates.app"))
        #expect(!model.canChangeLink)
        #expect(model.showsPathSwitch, "the PATH lines serve any copy")
    }

    @Test func anotherShellHasNoPathSwitch() async {
        recorder.update {
            $0.pathLines = .unsupported(shell: "/bin/tcsh")
            $0.shell = CommandLineSetup.Shell(kind: .unsupported(shell: "/bin/tcsh"))
        }
        let model = await model()

        #expect(!model.showsPathSwitch)
        #expect(model.unsupportedShell == "/bin/tcsh")
    }

    @Test func homebrewShowsNoSwitchesUnlessItsLinesAreIn() async {
        let brewed = CommandLineLink(
            path: "/opt/homebrew/bin/osmates",
            target: "/Applications/OSMates.app/Contents/Helpers/osmates")
        recorder.update { $0.homebrew = brewed }
        let model = await model()
        #expect(model.shape == .homebrew(brewed))
        #expect(!model.showsPathSwitch)

        recorder.update { $0.pathLines = .on }
        await model.refresh()
        #expect(model.showsPathSwitch, "until its lines are out")

        let byHand = CommandLineLink(path: "/usr/local/bin/osmates", target: brewed.target)
        recorder.update {
            $0.homebrew = nil
            $0.byHand = byHand
        }
        await model.refresh()
        #expect(model.shape == .byHand(byHand))
        recorder.update { $0.personal = .thisApp }
        await model.refresh()
        #expect(model.shape == .switches, "a personal link shows the switches")
    }

    @Test func aFailureIsAnExplanation() async {
        recorder.update { $0.failure = CocoaError(.fileWriteNoPermission) }
        let model = await model()

        await model.setLinked(true)

        #expect(model.failure != nil)
        #expect(model.handLines == nil && !model.isLinked)
        recorder.update { $0.failure = nil }
        await model.setLinked(true)
        #expect(model.failure == nil)
    }

    @Test func repairsOnlyAfterACheckThatAllowsIt() async {
        let model = await model()
        recorder.update { $0.personal = .thisApp }
        for situation in [UpdateSituation.otherCopy(service), .replaced, .readOnly(service)] {
            await model.repairAtLaunch(after: situation)
        }
        #expect(recorder.state.withLock { $0.repairs } == 0)
        #expect(model.isLinked, "the check refreshes the switches even when nothing is repaired")

        await model.repairAtLaunch(after: .current)

        #expect(recorder.state.withLock { $0.repairs } == 1)
    }

    @MainActor final class LastCheck {
        var situation = UpdateSituation.current
    }

    @Test func linkingWaitsForTheLatestCheck() async {
        let check = LastCheck()
        let model = CommandLineModel(setup: recorder.setup, situation: { check.situation })
        await model.refresh()
        #expect(model.canChangeLink)

        check.situation = .otherCopy(service)
        await model.setLinked(true)

        #expect(recorder.writes.isEmpty, "another copy runs the service")
        #expect(model.linkNote == .serviceElsewhere(version: "0.4.0", app: service.application))
        #expect(!model.canChangeLink)
    }

    @Test func anEarlierRefreshNeverLandsAfterALaterOne() async {
        let model = await model()
        let hold = CommandLineRecorder.Hold()
        recorder.update { $0.readHold = hold }
        let earlier = Task { await model.refresh() }
        await hold.waitUntilPaused()

        recorder.update { $0.personal = .thisApp }
        await model.refresh()
        #expect(model.isLinked)
        hold.release()
        await earlier.value

        #expect(model.isLinked, "the earlier refresh read the link before it was made")
    }

    @Test func oneWriteAtATime() async {
        let model = await model()
        let hold = CommandLineRecorder.Hold()
        recorder.update { $0.writeHold = hold }
        let first = Task { await model.setPathOn(true) }
        await hold.waitUntilPaused()

        #expect(model.isChanging && !model.canChangePath && !model.canChangeLink)
        await model.setPathOn(true)
        await model.setLinked(true)
        hold.release()
        await first.value

        #expect(recorder.writes == ["addPath"])
        #expect(!model.isChanging && model.isPathOn && model.canChangePath)
    }
}

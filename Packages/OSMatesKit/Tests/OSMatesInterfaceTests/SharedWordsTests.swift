import AppKit
import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

struct SharedWordsTests {
    // An ellipsis only where the action asks for more before it acts.
    @Test func actionsThatAskEndInAnEllipsis() {
        let asking: Set<MachineAction> = [
            .forceStop, .undoAgentSession, .takeSnapshot, .openSettings, .isolate, .insertDisc, .compactDisk,
            .exportDisk, .moveToVolume, .stopCreating, .delete, .newFromTemplate, .updateMacOS, .rename,
        ]
        for action in MachineAction.allCases {
            #expect(action.title.hasSuffix("…") == asking.contains(action), "\(action)")
            #expect(!action.help.isEmpty && !action.help.hasSuffix("."), "\(action)")
        }
    }

    @Test func noWordHasADashOrAMiddleDot() {
        let words =
            MachineAction.allCases.flatMap { [$0.title, $0.help] }
            + MachineStatusWordsTests.overlays.map(\.title) + MachineStatusWordsTests.phases.map { $0.title() }
            + Self.recoveryActions.map { $0.title() } + AgentProfile.allCases.flatMap { [$0.title, $0.detail] }
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }

    static let recoveryActions: [RecoveryAction] = [
        .start(machine: "m", withoutNetwork: false, queue: false),
        .start(machine: "m", withoutNetwork: true, queue: false),
        .start(machine: "m", withoutNetwork: false, queue: true), .startFromDisk(machine: "m"), .shutDown(machine: "m"),
        .resumeCreation(name: "m", file: nil), .resumeCreation(name: "m", file: .iso), .delete(name: "m"),
        .signIn(machine: "m", locked: false), .setPassword(machine: "m"), .renewHostKey(machine: "m"),
        .snapshotWithoutMemory(machine: "m"), .pushWorkspace(machine: "m"), .listImages,
        .openPage(.windowsArm64Download), .openLoginItems, .captureScreen(machine: "m"),
        .changeDiscAnyway(machine: "m", .eject(drive: 1, force: true)),
        .changeDiscAnyway(machine: "m", .insert(URL(filePath: "/a.iso"), drive: 1, force: true)),
        .insertDisc(machine: "m"),
    ]

    @Test(arguments: recoveryActions)
    func everyRecoveryActionHasItsOwnTitle(_ action: RecoveryAction) {
        #expect(!action.title().isEmpty)
    }

    @Test func recoveryTitlesNameTheirResult() {
        #expect(
            RecoveryAction.start(machine: "m", withoutNetwork: true, queue: false).title() == "Start Without Network")
        #expect(RecoveryAction.start(machine: "m", withoutNetwork: false, queue: true).title() == "Wait to Start")
        #expect(RecoveryAction.start(machine: "m", withoutNetwork: false, queue: false).title() == "Start")
        let resume = RecoveryAction.resumeCreation(name: "m", file: .iso)
        #expect(resume.title() == "Resume")
        #expect(resume.title(needsFile: true) == "Choose the File and Resume…")
        #expect(RecoveryAction.shutDown(machine: "m").title() == "Shut Down")
        let eject = RecoveryAction.changeDiscAnyway(machine: "m", .eject(drive: 1, force: true))
        #expect(eject.title() == "Eject Anyway")
        #expect(RecoveryAction.insertDisc(machine: "m").title() == "Insert Disc…")
    }

    @Test func profilesGoFromTheLeastToTheMost() {
        #expect(AgentProfile.ordered == [.readOnly, .operator, .full])
        #expect(AgentProfile.ordered.map(\.title) == ["Read Only", "Operator", "Full"])
    }

    @Test func outcomesReadAlikeInActivityAndRecordings() {
        for result in AuditOutcome.Result.allCases {
            #expect(result.title == ActivityRow.Outcome(result).title)
            #expect(NSImage(systemSymbolName: result.symbolName, accessibilityDescription: nil) != nil)
        }
        #expect(ActivityRow.Outcome.pending.title == "Running")
        #expect(
            NSImage(systemSymbolName: ActivityRow.Outcome.unreadable.symbolName, accessibilityDescription: nil) != nil)
    }

    @Test func forceStopAsksWithTheMachinesNameInQuotes() {
        let words = ConfirmationWords.forceStop(machine: "ubuntu", warning: .updates)
        #expect(words.title == "Force “ubuntu” to stop?")
        #expect(words.action == "Force Stop")
        #expect(words.message.hasPrefix("Windows is installing updates."))
    }

    @Test func undoAgentSessionSaysWhatIsLostAndWhatIsSavedFirst() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let running = ConfirmationWords.undoAgentSession(
            agent: "Codex", machine: "win11", returnsTo: date, isRunning: true, savedFirst: .wholeMachine)
        #expect(running.title == "Undo Codex’s session on “win11”?")
        #expect(running.message.contains("It’s turned off without shutting down"))
        #expect(running.message.hasSuffix("OSMates saves the machine as it is first."))
        #expect(running.action == "Undo Session")
        let unknown = ConfirmationWords.undoAgentSession(
            agent: "Codex", machine: "win11", returnsTo: date, isRunning: nil, savedFirst: nil)
        #expect(unknown.message.contains("If it’s running"))
        let stopped = ConfirmationWords.undoAgentSession(
            agent: "Codex", machine: "win11", returnsTo: date, isRunning: false, savedFirst: .notAsked)
        #expect(!stopped.message.contains("turned off"))
        #expect(stopped.message.hasSuffix("Nothing is saved first."))
    }

    @Test func theNetworkRestartQuestionOffersLater() {
        let words = ConfirmationWords.networkRestart(machine: "ubuntu")
        #expect(words.title == "Restart “ubuntu” to limit its network?")
        #expect(words.alternative == "Restart Later")
        #expect(ConfirmationWords.relaySpeed(machine: "ubuntu").contains("a sixth of the usual speed"))
    }

    @Test func soundSaysWhatThisRunDoesAndWhatTheNextStartChanges() {
        let settings = SoundSettings(muted: false, microphone: true)
        let report = SoundReport(
            settings: settings, thisRun: FrameworkSound(plays: true, records: false), microphone: .nextStart)
        #expect(
            SoundWords.lines(report) == [
                "This run plays on the Mac’s output", "This run records silence",
                "From the next start: sound on, microphone on",
            ])
        let engine = SoundReport(settings: settings, microphone: .live, input: "MacBook Pro Microphone")
        #expect(
            SoundWords.lines(engine) == [
                "Plays on the Mac’s output when the machine plays", "The machine hears MacBook Pro Microphone",
            ])
        let status = SoundStatus(settings: SoundSettings(muted: true, microphone: false))
        #expect(
            SoundWords.lines(status) == ["The Mac plays nothing from this machine", "The machine hears no microphone"])
    }

    @Test func clipboardPhrasesAreWholeAndListTheParts() {
        let locale = Locale(identifier: "en_US")
        let zone = TimeZone(identifier: "UTC") ?? .gmt
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let carry = ClipboardTransfer(
            direction: .toMac, parts: [.text, .image], bytes: 10,
            leftOut: [ClipboardLeftOut(.files, "Too large to copy.")],
            date: date)
        let time = Formats.time(date, locale: locale, timeZone: zone)
        #expect(ClipboardWords.channel(.ready(user: "me"), locale: locale) == "Ready for me")
        #expect(
            ClipboardWords.lastCopy(carry, locale: locale, timeZone: zone) == "Text and image, to the Mac, \(time)")
        #expect(carry.leftOut.map(ClipboardWords.leftOut) == ["Left out: files. Too large to copy."])
        let nothing = ClipboardTransfer(direction: .toGuest, parts: [], bytes: 0, date: date)
        #expect(
            ClipboardWords.lastCopy(nothing, locale: locale, timeZone: zone) == "Nothing, to the machine, \(time)")
        #expect(ClipboardSharing.allCases.map(\.title) == ["Off", "Mac to Machine", "Machine to Mac", "Both Ways"])
        #expect(
            ClipboardWords.channel(.copying(.toGuest, fraction: 0.5), locale: locale) == "Copying to the machine 50%")
    }

    @Test(.timeLimit(.minutes(1)))
    func aBetaSaysSoInAbout() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "about-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func bundle(_ version: String, channel: String? = nil) throws -> Bundle {
            let app = folder.appending(path: "\(version)-\(channel ?? "none").app/Contents")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleIdentifier": "test.\(version)"]
            info["OSMatesReleaseChannel"] = channel
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appending(path: "Info.plist"))
            return try #require(Bundle(url: app.deletingLastPathComponent()))
        }
        #expect(AboutPanel.version(of: try bundle("0.3.0")) == "Version 0.3.0 beta")
        #expect(AboutPanel.version(of: try bundle("1.2.0")) == "1.2.0")
        #expect(AboutPanel.version(of: try bundle("1.2.0", channel: "beta")) == "Version 1.2.0 beta")
    }
}

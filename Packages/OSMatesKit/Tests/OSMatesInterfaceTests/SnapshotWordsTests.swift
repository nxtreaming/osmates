import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// The Snapshots view's words (ADR-0155 point 10).
struct SnapshotWordsTests {
    static let hardware = MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil)
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func record(
        _ name: String = "Fresh install", memory: Bool = false, crashConsistent: Bool = false,
        origin: SnapshotOrigin = .manual, kept: Bool = false
    ) -> SnapshotRecord {
        SnapshotRecord(
            name: name, createdAt: at, includesMemory: memory, isCrashConsistent: crashConsistent, origin: origin,
            hardware: hardware, isKept: kept)
    }

    static let origins: [SnapshotOrigin] = [
        .manual,
        .agentSession(
            AgentSessionMark(
                clientKey: "claude-code", clientName: "Claude Code",
                session: .process(MachineOwner(processIdentifier: 1, startedAt: at)), startedAt: at)),
        .agent(client: "Codex"), .beforeRevert(target: "clean", undoing: nil),
        .beforeRevert(target: "clean", undoing: "Codex"),
        .schedule(.hourly), .schedule(.daily), .schedule(.never),
        .beforeUpdate(from: AppBuild(version: "0.9.1", signature: "a"), to: AppBuild(version: "0.9.2", signature: "b")),
        .beforeDrivers(set: "virtio-win 0.1.302", at: at), .guest(account: "alex"), .beforeGuestRevert(target: "clean"),
        .codeSession(agent: .claude, at: at),
        .beforeMacOSUpdate(MacOSUpdateMark(from: macOS("27.0.1"), to: macOS("27.2"), requested: false)),
        .beforeMacOSUpdate(MacOSUpdateMark(from: macOS("27.0.1"), to: macOS("27.2"), requested: true)),
    ]

    static func macOS(_ text: String) -> MacOSVersion {
        guard let version = MacOSVersion(text) else { preconditionFailure("\(text) is a version") }
        return version
    }

    // Contents names the crash-consistent case, which the row's value and the inspector explain in full.
    @Test func contentsSayWhatTheSnapshotHolds() {
        #expect(SnapshotWords.contents(Self.record(memory: true)) == "Memory and disk")
        #expect(SnapshotWords.contents(Self.record()) == "Disk")
        let crash = SnapshotDetails(record: Self.record(crashConsistent: true), reclaimableBytes: nil, hasScreen: false)
        #expect(SnapshotWords.contents(crash.record) == "Disk, as after a power cut")
        #expect(SnapshotWords.value(crash) == SnapshotWords.caveat)
        #expect(SnapshotWords.caveat.contains("as after a power cut"))
        #expect(
            SnapshotWords.value(SnapshotDetails(record: Self.record(), reclaimableBytes: nil, hasScreen: false)) == nil)
    }

    @Test func eachOriginHasAColumnWordAndASentence() {
        let words = Self.origins.map(SnapshotWords.origin)
        #expect(
            words == [
                "Manual", "Agent Session", "Agent", "Before Revert", "Before Revert", "Hourly", "Daily", "Scheduled",
                "Update", "Windows Drivers", "Program in the Machine", "Before Revert", "Coding Session",
                "macOS Update", "macOS Update",
            ])
        #expect(SnapshotWords.originDetail(Self.origins[13]) == "Saved while Software Update offered macOS 27.2")
        #expect(SnapshotWords.originDetail(Self.origins[14]) == "Saved before Update macOS installed 27.2")
        #expect(SnapshotWords.originDetail(.agent(client: "Codex")) == "Taken by Codex")
        #expect(
            SnapshotWords.originDetail(.codeSession(agent: .codex, at: Self.at))
                .hasPrefix("Taken as you opened Codex CLI at "))
        for origin in Self.origins {
            let detail = SnapshotWords.originDetail(origin)
            #expect(!detail.isEmpty && !detail.hasSuffix("."), "\(origin)")
        }
    }

    // A row reads its name first, which the UI tests find it by, and Kept when it is.
    @Test func aRowReadsAsOneLine() {
        let details = SnapshotDetails(record: Self.record(kept: true), reclaimableBytes: nil, hasScreen: true)
        let label = SnapshotWords.label(details)
        #expect(label.hasPrefix("Fresh install, "))
        #expect(label.hasSuffix(", Disk, Manual, Kept"))
        #expect(SnapshotWords.keep(details.record) == "Keep “Fresh install”")
    }

    @Test func createdNamesTheDay() {
        let locale = Locale(identifier: "en_US")
        #expect(SnapshotWords.created(.now, locale: locale).hasPrefix("Today"))
        #expect(SnapshotWords.created(Self.at, locale: locale).contains("2027"))
    }

    @Test func revertSaysWhatIsLostAndWhatIsSavedFirst() {
        let target = Self.record(memory: true)
        let plan = SnapshotsModel.RevertPlan(
            machine: "debian", target: target, afterwards: .resumes,
            hardware: .init(
                from: Self.hardware, to: MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 1, display: nil)),
            savedFirst: .disk(runningWorkIsLost: true), revertIsDefault: true)

        let words = SnapshotWords.revert(plan)

        #expect(words.title == "Revert “debian” to “Fresh install”?")
        #expect(words.action == "Revert")
        #expect(words.message.hasPrefix("What “debian” wrote since "))
        #expect(words.message.contains("The machine resumes where it was then."))
        #expect(words.message.contains("“debian” goes back to 2 processors and \(Formats.size(4 << 30))."))
        #expect(words.message.hasSuffix(ConfirmationWords.savedFirst(.disk(runningWorkIsLost: true))))
    }

    @Test func deleteSaysWhatItFreesWhenKnown() {
        let known = SnapshotWords.delete(
            SnapshotDetails(record: Self.record(), reclaimableBytes: 1_200_000_000, hasScreen: false))
        #expect(known.title == "Delete “Fresh install”?" && known.action == "Delete")
        #expect(known.message.hasPrefix("This frees about \(Formats.fileSize(1_200_000_000))."))
        let unknown = SnapshotWords.delete(
            SnapshotDetails(record: Self.record(), reclaimableBytes: nil, hasScreen: false))
        #expect(unknown.message == "You can’t undo this action.")
    }

    // The inspector's line says what the revert's alert says: a stopped machine stays stopped after a disk snapshot.
    @Test func theInspectorSaysWhatARevertDoes() {
        #expect(SnapshotWords.revertNote(.resumes).contains("with its apps open"))
        #expect(SnapshotWords.revertNote(.restarts).contains("restarts the machine"))
        #expect(SnapshotWords.revertNote(.staysStopped).contains("stays stopped"))
    }

    @Test func noWordHasADashOrAMiddleDot() {
        let plan = SnapshotsModel.RevertPlan(
            machine: "debian", target: Self.record(), afterwards: .restarts, hardware: nil, savedFirst: .notAsked,
            revertIsDefault: false)
        let actions: [SnapshotsModel.Action] = [.preview, .take, .revert, .delete, .rename, .keep]
        let words =
            Self.origins.flatMap { [SnapshotWords.origin($0), SnapshotWords.originDetail($0)] }
            + SnapshotSort.Key.allCases.map(SnapshotWords.column)
            + actions.map {
                SnapshotWords.failureTitle($0, machine: "debian")
            } + [
                SnapshotWords.caveat, SnapshotWords.sizeHelp, SnapshotWords.revert(plan).message,
            ] + [.resumes, .restarts, .staysStopped].map(SnapshotWords.revertNote)
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }
}

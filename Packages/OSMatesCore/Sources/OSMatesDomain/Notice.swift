import Foundation

// What osmatesd keeps for the person until the app tells them, by a stable id: a repeat replaces it (ADR-0110).
public struct NoticeID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static func ready(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "ready-\(machine)") }
    public static func creation(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "creation-\(machine)") }
    public static func hang(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "hang-\(machine)") }
    public static func login(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "login-\(machine)") }
    public static func memory(_ machine: VirtualMachineID) -> NoticeID { NoticeID(rawValue: "memory-\(machine)") }
    public static func watchdog(_ machine: VirtualMachineID) -> NoticeID {
        NoticeID(rawValue: "watchdog-\(machine)")
    }
    // Once for each version Software Update offers the machine (ADR-0133).
    public static func macOSSave(_ machine: VirtualMachineID, offered: MacOSVersion?) -> NoticeID {
        NoticeID(rawValue: "macos-save-\(machine)-\(offered?.description ?? "update")")
    }
    public static let room = NoticeID(rawValue: "room")
    // The Mac's memory, one notice whatever the machines (ADR-0170).
    public static let hostMemory = NoticeID(rawValue: "host-memory")
    // A newer release of OSMates; a newer one still takes its place (ADR-0240).
    public static let update = NoticeID(rawValue: "update")
    // Event sequences start again with each osmatesd, and a diff's notification outlives it.
    public static func diff(_ sequence: UInt64, startedAt: Date) -> NoticeID {
        NoticeID(rawValue: "diff-\(Int64(startedAt.timeIntervalSince1970 * 1000))-\(sequence)")
    }
    // Each comparison's own, kept as a diff's is (ADR-0168).
    public static func returnPaths(_ sequence: UInt64, startedAt: Date) -> NoticeID {
        NoticeID(rawValue: "paths-\(Int64(startedAt.timeIntervalSince1970 * 1000))-\(sequence)")
    }

    public var isHang: Bool { rawValue.hasPrefix("hang-") }
    public var isMacOSSave: Bool { rawValue.hasPrefix("macos-save-") }

    public var description: String { rawValue }

    // A diff's and a share's changed files stay; the others go with what they say.
    public var isWithdrawable: Bool {
        self == .room || self == .hostMemory || self == .update
            || ["ready-", "creation-", "hang-", "login-", "memory-", "watchdog-", "macos-save-"].contains {
                rawValue.hasPrefix($0)
            }
    }
}

// How a new machine came to be, which its ready notice says (ADR-0110, ADR-0117).
public enum CreationKind: Codable, Hashable, Sendable {
    case installed(GuestOperatingSystem)
    // A Linux machine from its image.
    case downloaded
    // Another app's machine, whose disk was converted.
    case imported
}

// Structured notice details let clients localize the text; osmatesd supplies the default wording (ADR-0104).
public enum NoticeSubject: Codable, Hashable, Sendable {
    case ready(machine: VirtualMachineID, name: String, kind: CreationKind)
    case creationStopped(machine: VirtualMachineID, name: String, explanation: Explanation)
    // `worker` is the machine's worker process, which the app compares with the app in front.
    case notResponding(machine: VirtualMachineID, name: String, hasDisplay: Bool, worker: Int32?)
    case roomRunningLow(volume: String, free: UInt64)
    // `resumesAt` is nil when a machine waits at a full volume, which continues once there is room.
    case pausedForRoom(volume: String, names: [String], full: Bool, resumesAt: UInt64?)
    case diffTaken(machine: VirtualMachineID, name: String, path: String, changes: Int, returnPaths: Int)
    // A machine set to start at login that osmatesd left out or that did not run (ADR-0123).
    case notStartedAtLogin(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A person's creation that asked to start its machine once ready, which osmatesd could not start (ADR-0233).
    case notStartedWhenReady(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A running machine's worker stayed over its memory budget (ADR-0149).
    case overMemoryBudget(machine: VirtualMachineID, name: String, memory: MachineMemory)
    // macOS stayed critically short of memory while these library machines ran, largest first (ADR-0170).
    case macLowOnMemory(machines: [MemoryHolder])
    // A machine its watchdog left stopped, the fourth time in an hour or after a start that failed (ADR-0158).
    case stoppedByWatchdog(machine: VirtualMachineID, name: String, explanation: Explanation)
    // A running macOS machine OSMates could not save while Software Update offered it an update (ADR-0133).
    case macOSUpdateNotSaved(machine: VirtualMachineID, name: String, offered: MacOSVersion?, reason: String)
    // Files the Mac can run that programs in the machine changed in its writable shares: the first
    // `Notice.shownReturnPaths` of `count` (ADR-0168).
    case returnPathsChanged(machine: VirtualMachineID, name: String, changes: [ReturnPathChange], count: Int)
    // osmatesd's check of the appcast found a newer release (ADR-0240).
    case updateAvailable(ReleaseOffer)
}

public struct Notice: Codable, Hashable, Sendable, Identifiable {
    public var id: NoticeID
    // osmatesd's order of changes, which the app's poll follows.
    public var sequence: UInt64
    public var subject: NoticeSubject
    public var date: Date
    // The app posted it or chose not to, and never posts it again.
    public var isHandled: Bool
    public var isWithdrawn: Bool

    public init(
        id: NoticeID, sequence: UInt64, subject: NoticeSubject, date: Date = .now, isHandled: Bool = false,
        isWithdrawn: Bool = false
    ) {
        self.id = id
        self.sequence = sequence
        self.subject = subject
        self.date = date
        self.isHandled = isHandled
        self.isWithdrawn = isWithdrawn
    }

    // A creation that took this long is one the person may have left.
    public static let longCreation = Duration.seconds(120)
    // After the worker's `guestUnresponsive`, which comes 30 seconds into a silence with a still screen: about two
    // minutes since the agent last answered.
    public static let hangWait = Duration.seconds(90)
    public static let repeatAfter = Duration.seconds(30 * 60)
    // How long macOS stays critically short of memory before the person hears which machines hold it (ADR-0170).
    public static let pressureWait = Duration.seconds(30)
    // For an app that comes late.
    public static let withdrawnKept = Duration.seconds(10 * 60)
    public static let kept = 100
    // An app that asked this recently follows notices, as an app follows questions (ADR-0077 point 7).
    public static let appFollows = Duration.seconds(40)
    public static let openAgain = Duration.seconds(10 * 60)
    public static let longestWait = Duration.seconds(30)

    public static let diffCategory = "workspace-diff"
    // Show in Finder, as a diff's (ADR-0168).
    public static let returnPathsCategory = "share-return-paths"
    // The files a share's notice carries, which Show in Finder selects.
    public static let shownReturnPaths = 20
    // Registered as a set when the app starts: the center replaces its categories whole.
    public static let actionSets: [[NoticeAction]] = [
        [], [.start], [.resume], [.resumeFile], [.page], [.resume, .page], [.resumeFile, .page], [.snapshots],
    ]
    public static let categories = actionSets.map(category(of:))

    public static func category(of actions: [NoticeAction]) -> String {
        (["notice"] + actions.map(\.rawValue)).joined(separator: ".")
    }

    public var machine: VirtualMachineID? {
        switch subject {
        case .ready(let machine, _, _), .creationStopped(let machine, _, _), .notResponding(let machine, _, _, _),
            .diffTaken(let machine, _, _, _, _), .notStartedAtLogin(let machine, _, _),
            .notStartedWhenReady(let machine, _, _),
            .overMemoryBudget(let machine, _, _), .stoppedByWatchdog(let machine, _, _),
            .macOSUpdateNotSaved(let machine, _, _, _),
            .returnPathsChanged(let machine, _, _, _):
            machine
        case .roomRunningLow, .pausedForRoom, .macLowOnMemory, .updateAvailable:
            nil
        }
    }

    public var thread: String {
        if case .macLowOnMemory = subject { return "memory" }
        if case .updateAvailable = subject { return "update" }
        return machine.map { "machine-\($0)" } ?? "volume"
    }

    public var isWithdrawable: Bool {
        id.isWithdrawable
    }

    public var makesSound: Bool {
        switch subject {
        case .roomRunningLow, .pausedForRoom: true
        default: false
        }
    }

    // The event with the machine's name, in sentence case without ending punctuation, as the app's notifications word
    // themselves (ADR-0155 point 16).
    public var title: String {
        switch subject {
        case .ready(_, let name, _): "\(name) is ready"
        case .creationStopped(_, let name, _): "Creating \(name) stopped"
        case .notResponding(_, let name, _, _): "\(name) isn’t responding"
        case .roomRunningLow(let volume, _): "\(volume) is almost full"
        case .pausedForRoom(_, let names, _, _):
            names.count == 1 ? "\(names[0]) paused for disk space" : "\(names.count) machines paused for disk space"
        case .diffTaken(_, let name, _, _, _): name
        case .notStartedAtLogin(_, let name, _): "\(name) didn’t start at login"
        case .notStartedWhenReady(_, let name, _): "\(name) is ready but didn’t start"
        case .overMemoryBudget(_, let name, _): "\(name) uses too much memory"
        case .macLowOnMemory: "Your Mac is low on memory"
        case .stoppedByWatchdog(_, let name, _): "\(name) stopped responding"
        case .macOSUpdateNotSaved(_, let name, let offered, _):
            "\(name) wasn’t saved before \(offered.map { "macOS \($0)" } ?? "a macOS update")"
        case .returnPathsChanged(_, let name, _, _): "\(name) changed files this Mac can run"
        case .updateAvailable: "Update available"
        }
    }

    // A guest's piece of a creation's explanation shows escaped and cut, as in the library's alerts (ADR-0102).
    public var body: String {
        switch subject {
        case .ready(_, _, .installed(.windows)): "Windows finished installing."
        case .ready(_, _, .installed(.macOS)): "macOS finished installing."
        case .ready(_, _, .installed(.linux)), .ready(_, _, .installed(.freeBSD)), .ready(_, _, .downloaded):
            "Its disk image finished downloading."
        case .ready(_, _, .imported): "Its disk finished converting."
        case .creationStopped(_, _, let explanation): explanation.description
        case .notResponding(_, _, true, _):
            "Its guest agent has not answered for 2 minutes and its screen has not changed."
        case .notResponding(_, _, false, _): "Its guest agent has not answered for 2 minutes."
        case .roomRunningLow(_, let free):
            "\(Self.spoken(free)) free, not counting purgeable space. Running machines pause if it runs out."
        case .pausedForRoom(let volume, let names, let full, let resumesAt):
            Self.paused(volume: volume, names: names, full: full, resumesAt: resumesAt)
        case .diffTaken(_, _, _, let changes, let returnPaths):
            (changes == 1 ? "1 file changed, " : "\(changes) files changed, ")
                + (returnPaths == 1 ? "1 of them a return path." : "\(returnPaths) of them return paths.")
                + " The diff was taken as the machine stopped."
        case .notStartedAtLogin(_, _, let explanation), .notStartedWhenReady(_, _, let explanation):
            explanation.description
        case .overMemoryBudget(_, _, let memory): memory.noticeBody
        case .macLowOnMemory(let machines): Self.lowOnMemory(machines)
        case .stoppedByWatchdog(_, _, let explanation): explanation.description
        case .macOSUpdateNotSaved(_, _, _, let reason):
            (reason.hasSuffix(".") ? reason : reason + ".")
                + " OSMates tries again in 30 minutes. Until then, installing the update has no way back."
        case .returnPathsChanged(_, _, let changes, let count): Self.returnPaths(changes, count: count)
        case .updateAvailable(let offer): "OSMates \(offer.shown) is available."
        }
    }

    // The guest named the files: their names show escaped (ADR-0102).
    private static func returnPaths(_ changes: [ReturnPathChange], count: Int) -> String {
        let shares = Set(changes.map(\.share))
        let names = changes.prefix(3).map { change in
            GuestText.escaped(shares.count > 1 ? "\(change.share)/\(change.path)" : change.path)
        }
        let more = max(0, count - names.count)
        let list = more > 0 ? names.joined(separator: ", ") + " and \(more) more" : listed(names)
        let place = shares.count == 1 ? "shared folder \(shares.first ?? "")" : "its shared folders"
        return "\(list) changed in \(place). Check them before git or an editor on this Mac runs them."
    }

    // In Activity Monitor's units, as a machine's budget is worded (ADR-0149 point 5).
    private static func lowOnMemory(_ machines: [MemoryHolder]) -> String {
        let shown = machines.prefix(3).enumerated().map { index, holder in
            (index == 0 ? "\(holder.name) runs with " : "\(holder.name) with ") + MachineMemory.spoken(holder.memory)
        }
        let more = machines.count - shown.count
        let list = more > 0 ? shown.joined(separator: ", ") + " and \(more) more" : listed(shown)
        let which = machines.count == 1 ? "it" : "one"
        return "\(list). Shut \(which) down or suspend it to give its memory back."
    }

    private static func paused(volume: String, names: [String], full: Bool, resumesAt: UInt64?) -> String {
        let state = full ? "full" : "nearly full"
        let mark = full ? nil : resumesAt.map { "\(spoken($0)) free, not counting purgeable space" }
        guard names.count > 1 else {
            return "\(volume) is \(state). It continues by itself once "
                + (mark.map { "\(volume) has \($0)." } ?? "there is room.")
        }
        return "\(listed(names)) paused. \(volume) is \(state); they continue by themselves once "
            + (mark.map { "it has \($0)." } ?? "there is room.")
    }

    static func listed(_ names: [String]) -> String {
        let shown = Array(names.prefix(3))
        let more = names.count - shown.count
        if more > 0 {
            return shown.joined(separator: ", ") + " and \(more) more"
        }
        guard let last = shown.last, shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + " and \(last)"
    }

    // As PauseReason words its mark.
    private static func spoken(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    // In the order the categories name them: Start, Resume, the download page.
    public var actions: [RecoveryAction] {
        let offered: [RecoveryAction] =
            switch subject {
            case .ready(_, let name, _): [.start(machine: name, withoutNetwork: false, queue: false)]
            case .creationStopped(_, _, let explanation), .notStartedAtLogin(_, _, let explanation),
                .notStartedWhenReady(_, _, let explanation),
                .stoppedByWatchdog(_, _, let explanation):
                explanation.actions
            default: []
            }
        let ranked = offered.compactMap { action in
            NoticeAction(action).flatMap(NoticeAction.allCases.firstIndex(of:)).map { (action, $0) }
        }
        return Array(ranked.sorted { $0.1 < $1.1 }.map(\.0).prefix(Explanation.maximumActions))
    }

    public var category: String {
        if case .diffTaken = subject { return Self.diffCategory }
        if case .macOSUpdateNotSaved = subject { return Self.category(of: [.snapshots]) }
        if case .returnPathsChanged = subject { return Self.returnPathsCategory }
        return Self.category(of: actions.compactMap { NoticeAction($0) })
    }
}

// An action a notification offers, by its identifier in the notification's category: what the library performs and
// discards nothing. Deleting and a start from the disk stay in the app, which asks again.
public enum NoticeAction: String, CaseIterable, Sendable {
    case start
    case resume
    case resumeFile = "resume-file"
    case page
    // The machine's Snapshots view, which no recovery action names.
    case snapshots

    public init?(_ action: RecoveryAction) {
        switch action {
        case .start(_, false, false): self = .start
        case .resumeCreation(_, nil): self = .resume
        case .resumeCreation(_, .some): self = .resumeFile
        case .openPage: self = .page
        default: return nil
        }
    }
}

// What osmatesd holds for the app, with its start: notices do not outlive it.
public struct NoticePage: Codable, Hashable, Sendable {
    public var startedAt: Date
    public var notices: [Notice]

    public init(startedAt: Date, notices: [Notice]) {
        self.startedAt = startedAt
        self.notices = notices
    }
}

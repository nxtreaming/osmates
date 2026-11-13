import Foundation

// GitHub Actions runners on this Mac: `slots` throwaway clones of `source` at once, each a runner GitHub registers for
// one job and removes after it (ADR-0184).
public struct CIRunnerPool: Codable, Hashable, Sendable {
    public static let longestName = 30
    public static let slotRange = 1...16
    // Virtualization.framework runs two macOS machines at once on a Mac (ADR-0017).
    public static let macOSSlots = 2
    // GitHub's limit for a runner's labels.
    public static let mostLabels = 100
    public static let longestLabel = 256
    public static let defaultGroup = 1
    public static let defaultAPI = URL(string: "https://api.github.com") ?? URL(filePath: "/")

    public var name: String
    // A machine or a template of the library.
    public var source: String
    public var slots: Int
    public var github: GitHubRunnerScope
    // GitHub's REST API: api.github.com, or a GitHub Enterprise Server's `https://<host>/api/v3`.
    public var api: URL
    // The person's credential whose value goes to `api`'s host in a header (ADR-0160).
    public var credential: String
    // Beside `self-hosted`, the system and `ARM64`.
    public var labels: [String]
    public var runnerGroup: Int
    // Nil: `actions-runner` in the account's home on Linux and macOS, `C:\actions-runner` on Windows.
    public var runnerFolder: String?
    // The runner runs as the user signed in at the screen.
    public var onDesktop: Bool

    public init(
        name: String, source: String, slots: Int = 1, github: GitHubRunnerScope, api: URL = Self.defaultAPI,
        credential: String, labels: [String] = [], runnerGroup: Int = Self.defaultGroup, runnerFolder: String? = nil,
        onDesktop: Bool = false
    ) {
        self.name = name
        self.source = source
        self.slots = slots
        self.github = github
        self.api = api
        self.credential = credential
        self.labels = labels
        self.runnerGroup = runnerGroup
        self.runnerFolder = runnerFolder
        self.onDesktop = onDesktop
    }

    public func validate() throws(CIRunnerError) {
        let bytes = Array(name.utf8)
        guard (1...Self.longestName).contains(bytes.count), bytes.allSatisfy(Self.isNameByte),
            bytes.first != UInt8(ascii: "-"), bytes.last != UInt8(ascii: "-")
        else { throw .invalidName(name) }
        guard Self.slotRange.contains(slots) else { throw .invalidSlots(slots) }
        try github.validate()
        guard api.scheme == "https", let host = api.host(), !host.isEmpty, api.query() == nil, api.fragment() == nil,
            api.user() == nil, api.password() == nil
        else { throw .invalidAPI(api.absoluteString) }
        guard labels.count + 3 <= Self.mostLabels else { throw .tooManyLabels(labels.count) }
        for label in labels {
            guard (1...Self.longestLabel).contains(label.utf8.count), !label.contains(","),
                label.unicodeScalars.allSatisfy({ !$0.properties.isWhitespace && $0.value >= 0x20 && $0.value != 0x7F })
            else { throw .invalidLabel(label) }
        }
        guard runnerGroup >= 1 else { throw .invalidGroup(runnerGroup) }
        if let runnerFolder {
            guard !runnerFolder.isEmpty, !runnerFolder.contains("\0"), runnerFolder.utf8.count <= 1024 else {
                throw .invalidFolder(runnerFolder)
            }
        }
    }

    // A macOS source's slots fit the framework's two machines.
    public func validate(for system: GuestOperatingSystem) throws(CIRunnerError) {
        try validate()
        if system == .macOS, slots > Self.macOSSlots {
            throw .tooManyMacOSSlots(slots)
        }
    }

    // GitHub's default labels of a self-hosted runner, then the pool's own, each once.
    public func runnerLabels(for system: GuestOperatingSystem) -> [String] {
        let defaults = ["self-hosted", Self.systemLabel(system), "ARM64"]
        var labels = defaults
        for label in self.labels where !labels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
            labels.append(label)
        }
        return labels
    }

    public static func systemLabel(_ system: GuestOperatingSystem) -> String {
        switch system {
        case .linux: "Linux"
        case .macOS: "macOS"
        case .windows: "Windows"
        case .freeBSD: "FreeBSD"
        }
    }

    // Where the base keeps GitHub's runner, as GitHub's download steps put it.
    public func runnerFolder(for system: GuestOperatingSystem, user: String) -> String {
        if let runnerFolder { return runnerFolder }
        return switch system {
        case .linux, .freeBSD: "/home/\(user)/actions-runner"
        case .macOS: "/Users/\(user)/actions-runner"
        case .windows: #"C:\actions-runner"#
        }
    }

    // GitHub's runner with a just-in-time configuration, which takes one job and exits. Windows runs a batch file
    // through cmd.exe only (ADR-0041 point 9).
    public func runnerCommand(for system: GuestOperatingSystem, user: String) -> [String] {
        let folder = runnerFolder(for: system, user: user)
        return switch system {
        case .linux, .macOS, .freeBSD: [folder.hasSuffix("/") ? "\(folder)run.sh" : "\(folder)/run.sh"]
        case .windows: ["cmd.exe", "/c", folder.hasSuffix(#"\"#) ? #"\#(folder)run.cmd"# : #"\#(folder)\run.cmd"#]
        }
    }

    // The runner reads its arguments from `ACTIONS_RUNNER_INPUT_<name>` and takes them out of its environment, so the
    // job's steps never see the configuration; GitHub's Actions Runner Controller starts runners this way.
    public static let configurationVariable = "ACTIONS_RUNNER_INPUT_JITCONFIG"

    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): true
        default: false
        }
    }
}

// A repository's runners, or an organization's when `repository` is nil.
public struct GitHubRunnerScope: Codable, Hashable, Sendable, CustomStringConvertible {
    public static let longestOwner = 39
    public static let longestRepository = 100

    public var owner: String
    public var repository: String?

    public init(owner: String, repository: String? = nil) {
        self.owner = owner
        self.repository = repository
    }

    // `owner/repository` or `organization`.
    public init(parsing text: String) throws(CIRunnerError) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { throw .invalidScope(text) }
        self.init(owner: String(parts[0]), repository: parts.count == 2 ? String(parts[1]) : nil)
        try validate()
    }

    // GitHub's rules for account and repository names, which also keep them one path segment each.
    public func validate() throws(CIRunnerError) {
        let ownerBytes = Array(owner.utf8)
        guard (1...Self.longestOwner).contains(ownerBytes.count),
            ownerBytes.allSatisfy({ Self.isAlphanumeric($0) || $0 == UInt8(ascii: "-") }),
            ownerBytes.first != UInt8(ascii: "-")
        else { throw .invalidScope(description) }
        if let repository {
            let bytes = Array(repository.utf8)
            guard (1...Self.longestRepository).contains(bytes.count), repository != ".", repository != "..",
                bytes.allSatisfy({
                    Self.isAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_")
                        || $0 == UInt8(ascii: ".")
                })
            else { throw .invalidScope(description) }
        }
    }

    // The REST API's path of the scope's runners.
    public var runnersPath: String {
        if let repository {
            return "repos/\(owner)/\(repository)/actions/runners"
        }
        return "orgs/\(owner)/actions/runners"
    }

    public var description: String {
        repository.map { "\(owner)/\($0)" } ?? owner
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default: false
        }
    }
}

public enum CIRunnerError: Error, Hashable, Sendable, CustomStringConvertible {
    case invalidName(String)
    case invalidSlots(Int)
    case tooManyMacOSSlots(Int)
    case invalidScope(String)
    case invalidAPI(String)
    case invalidLabel(String)
    case tooManyLabels(Int)
    case invalidGroup(Int)
    case invalidFolder(String)

    public var description: String {
        switch self {
        case .invalidName(let name):
            "\"\(name)\" is not a valid runner name: use 1 to \(CIRunnerPool.longestName) lowercase letters, digits "
                + "and hyphens, not starting or ending with a hyphen."
        case .invalidSlots(let slots):
            "\(slots) is not a number of slots: use \(CIRunnerPool.slotRange.lowerBound) to "
                + "\(CIRunnerPool.slotRange.upperBound)."
        case .tooManyMacOSSlots(let slots):
            "A Mac runs \(CIRunnerPool.macOSSlots) macOS machines at once, so a macOS runner has at most "
                + "\(CIRunnerPool.macOSSlots) slots, not \(slots)."
        case .invalidScope(let scope):
            "\"\(scope)\" is not a GitHub repository or organization: give owner/repository or organization."
        case .invalidAPI(let api):
            "\"\(api)\" is not GitHub's API: give an https URL such as https://api.github.com, without a query."
        case .invalidLabel(let label):
            "\"\(label)\" is not a runner label: use 1 to \(CIRunnerPool.longestLabel) characters without spaces or "
                + "commas."
        case .tooManyLabels(let count):
            "\(count) labels are too many: a runner has at most \(CIRunnerPool.mostLabels), its 3 default ones "
                + "included."
        case .invalidGroup(let group):
            "\(group) is not a runner group's id: use 1 for the default group, or the id GitHub gives."
        case .invalidFolder(let folder):
            "\"\(folder)\" is not a folder of the guest."
        }
    }
}

// What a pool's slots do now, as `osmates runner list` shows it.
public struct CIRunnerPoolStatus: Codable, Hashable, Sendable {
    public var pool: CIRunnerPool
    // The source's, once osmatesd read it.
    public var system: GuestOperatingSystem?
    public var slots: [CIRunnerSlot]
    // Runs that ended since osmatesd started, whatever their job did.
    public var runsEnded: Int
    public var lastFailure: CIRunnerFailure?

    public init(
        pool: CIRunnerPool, system: GuestOperatingSystem?, slots: [CIRunnerSlot], runsEnded: Int,
        lastFailure: CIRunnerFailure?
    ) {
        self.pool = pool
        self.system = system
        self.slots = slots
        self.runsEnded = runsEnded
        self.lastFailure = lastFailure
    }
}

public struct CIRunnerSlot: Codable, Hashable, Sendable {
    public var index: Int
    public var phase: CIRunnerPhase
    public var clone: String?
    // GitHub's id of the slot's runner, while it is registered.
    public var runner: Int?
    public var since: Date
    // Why a waiting slot waits.
    public var detail: String?

    public init(
        index: Int, phase: CIRunnerPhase, clone: String? = nil, runner: Int? = nil, since: Date, detail: String? = nil
    ) {
        self.index = index
        self.phase = phase
        self.clone = clone
        self.runner = runner
        self.since = since
        self.detail = detail
    }
}

public enum CIRunnerPhase: String, Codable, Hashable, Sendable, CaseIterable {
    // For one of the two macOS places, for the edition, or before trying again after a failure.
    case waiting
    // Cloning the source and starting the clone.
    case starting
    // Asking GitHub for the runner's configuration.
    case registering
    // The runner waits for its job or runs it.
    case running
    // Deleting the clone, and the runner from GitHub.
    case cleaning
}

public struct CIRunnerFailure: Codable, Hashable, Sendable {
    public var at: Date
    public var text: String

    public init(at: Date, text: String) {
        self.at = at
        self.text = text
    }
}

// A runner GitHub registered that osmatesd has not removed yet, kept across its restarts so none outlives its clone.
public struct CIRunnerRegistration: Codable, Hashable, Sendable {
    public var pool: String
    public var runner: Int
    public var github: GitHubRunnerScope
    public var api: URL
    public var credential: String

    public init(pool: String, runner: Int, github: GitHubRunnerScope, api: URL, credential: String) {
        self.pool = pool
        self.runner = runner
        self.github = github
        self.api = api
        self.credential = credential
    }
}

// What osmatesd keeps of its runners: the pools, and the registrations still to remove.
public struct CIRunnerRecord: Codable, Hashable, Sendable {
    public static let file = "Runners/runners.json"

    public var pools: [CIRunnerPool]
    public var registrations: [CIRunnerRegistration]

    public init(pools: [CIRunnerPool] = [], registrations: [CIRunnerRegistration] = []) {
        self.pools = pools
        self.registrations = registrations
    }
}

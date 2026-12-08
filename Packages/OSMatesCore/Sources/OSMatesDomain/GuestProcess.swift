import Foundation

// A program the guest agent runs and keeps, with its standard streams and exit status, until it is released.
public struct GuestProcessRequest: Codable, Hashable, Sendable {
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String?
    public var user: String?
    // Without input the program reads an empty file.
    public var takesInput: Bool
    // The agent kills the program and whatever holds its output open when it passes.
    public var timeout: Duration?
    // As the user signed in at the screen, on that user's desktop; `user` then names the account expected there.
    public var runsOnDesktop: Bool
    // Which code of a program built for more than one architecture runs. Nil leaves it to the guest.
    public var architecture: GuestArchitecture?

    public init(
        _ arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        user: String? = nil,
        takesInput: Bool = false,
        timeout: Duration? = nil,
        runsOnDesktop: Bool = false,
        architecture: GuestArchitecture? = nil
    ) {
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.user = user
        self.takesInput = takesInput
        self.timeout = timeout
        self.runsOnDesktop = runsOnDesktop
        self.architecture = architecture
    }

    public func validate() throws {
        guard let program = arguments.first, !program.isEmpty else { throw GuestRequestError.noProgram }
        if user?.isEmpty == true { throw GuestRequestError.emptyUser }
        for text in arguments + [workingDirectory, user].compactMap(\.self) where text.contains("\0") {
            throw GuestRequestError.nulCharacter(text)
        }
        for (name, value) in environment {
            guard !name.isEmpty, !name.contains("="), !name.contains("\0"), !value.contains("\0") else {
                throw GuestRequestError.invalidVariable(name)
            }
        }
        if let timeout, timeout <= .zero || timeout > GuestCommand.maximumTimeout {
            throw GuestRequestError.invalidTimeout(timeout)
        }
    }
}

// The guest's agent answers that it cannot choose where the system does not offer it.
public enum GuestArchitecture: String, Codable, Hashable, Sendable, CaseIterable {
    case arm64
    // x64 code, and Arm64EC code, which runs in an x64 process.
    case x64
}

// The machine and the agent's id for the process, written as "<machine>/<process>".
public struct GuestProcessID: Hashable, Sendable, Codable, LosslessStringConvertible {
    public var machine: VirtualMachineID
    public var process: String

    public init(machine: VirtualMachineID, process: String) {
        self.machine = machine
        self.process = process
    }

    public init?(_ description: String) {
        let parts = description.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let machine = VirtualMachineID(String(parts[0])), !parts[1].isEmpty else {
            return nil
        }
        self.init(machine: machine, process: String(parts[1]))
    }

    public var description: String {
        "\(machine)/\(process)"
    }

    // The host picks each program's id, so that it can ask again about a start whose answer it lost (ADR-0071).
    public static func make(machine: VirtualMachineID) -> GuestProcessID {
        GuestProcessID(machine: machine, process: makeProcess())
    }

    // 64 random bits.
    public static func makeProcess() -> String {
        var random = SystemRandomNumberGenerator()
        let number: UInt64 = random.next()
        let digits = String(number, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    // 16 lowercase hexadecimal digits, as the host makes them and the agent takes them.
    public static func isAgentID(_ process: String) -> Bool {
        process.utf8.count == 16 && process.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

// A program the guest agent started: the host's id for it, and the guest's process id, which messages name.
public struct GuestProcessStart: Codable, Hashable, Sendable {
    public var process: String
    public var pid: UInt32

    public init(process: String, pid: UInt32) {
        self.process = process
        self.pid = pid
    }
}

public enum GuestOutputStream: String, Codable, CodingKeyRepresentable, Hashable, Sendable, CaseIterable {
    case standardOutput = "stdout"
    case standardError = "stderr"
}

// Bytes of a stream from `offset`, its absolute position. Asking for an offset gives up the bytes before it.
public struct GuestOutputChunk: Codable, Hashable, Sendable {
    public var data: Data
    public var offset: UInt64
    // The stream has closed and `data` reaches its last byte.
    public var isEnd: Bool

    public init(data: Data, offset: UInt64, isEnd: Bool) {
        self.data = data
        self.offset = offset
        self.isEnd = isEnd
    }
}

public struct GuestProcessState: Codable, Hashable, Sendable {
    public var isRunning: Bool
    public var exitCode: Int32?
    public var signal: Int32?
    public var timedOut: Bool

    public init(isRunning: Bool, exitCode: Int32? = nil, signal: Int32? = nil, timedOut: Bool = false) {
        self.isRunning = isRunning
        self.exitCode = exitCode
        self.signal = signal
        self.timedOut = timedOut
    }
}

// Windows guests end the program for each of them.
public enum GuestSignal: String, Codable, Hashable, Sendable, CaseIterable {
    case interrupt, terminate, kill
}

public enum GuestProcessLimits {
    // What one request to the agent carries, and how long one waits for a stream or the program.
    public static let maximumChunk = 512 * 1024
    // The signals a guest can end a program with: Linux numbers its real-time ones up to 64, signal(7).
    public static let signals: ClosedRange<Int32> = 1...64
    public static let maximumWait = Duration.seconds(10)
    // The agent keeps an ended program this long after it was last asked about, longer than a follower follows a
    // silent agent; the worker forgets a program nobody asked about as long (ADR-0071).
    public static let keptUnasked = Duration.seconds(70 * 60)
}

public enum GuestFileKind: String, Codable, Hashable, Sendable {
    case file, directory, symlink, other
}

public struct GuestFileStatus: Codable, Hashable, Sendable {
    public var kind: GuestFileKind
    public var size: UInt64

    public init(kind: GuestFileKind, size: UInt64) {
        self.kind = kind
        self.size = size
    }
}

public struct GuestFileDigest: Codable, Hashable, Sendable {
    public var size: UInt64
    // Lowercase hexadecimal.
    public var sha256: String

    public init(size: UInt64, sha256: String) {
        self.size = size
        self.sha256 = sha256
    }
}

// What a person at the guest's screen sees, as the guest agent reports it.
public struct GuestSessionState: Codable, Hashable, Sendable {
    public var isGraphical: Bool
    public var user: String?
    public var showsLoginScreen: Bool
    // Nil when the guest cannot tell.
    public var isLocked: Bool?
    public var dialogs: [GuestDialog]
    // Windows' local time less UTC, in seconds, which its clock on the screen shows; nil from a guest that keeps its
    // real-time clock in UTC (ADR-0065).
    public var utcOffset: Int?
    // Whether macOS lets OSMates Agent, the signed-in user's session helper, use accessibility features; nil without
    // a helper or outside macOS (ADR-0081).
    public var isAccessibilityAllowed: Bool?
    // The bytes of memory macOS can use, as its agent reads hw.memsize_usable; nil outside macOS (ADR-0177).
    public var usableMemory: UInt64?

    public init(
        isGraphical: Bool, user: String? = nil, showsLoginScreen: Bool = false, isLocked: Bool? = nil,
        dialogs: [GuestDialog] = [], utcOffset: Int? = nil, isAccessibilityAllowed: Bool? = nil,
        usableMemory: UInt64? = nil
    ) {
        self.isGraphical = isGraphical
        self.user = user
        self.showsLoginScreen = showsLoginScreen
        self.isLocked = isLocked
        self.dialogs = dialogs
        self.utcOffset = utcOffset
        self.isAccessibilityAllowed = isAccessibilityAllowed
        self.usableMemory = usableMemory
    }

    // Whether someone is signed in and can use the screen. Nil when someone is signed in and the guest cannot tell
    // whether the screen is locked, as macOS, which has no public way to ask.
    public var isSignedIn: Bool? {
        guard user != nil, !showsLoginScreen else { return false }
        return isLocked.map { !$0 }
    }
}

// What has the keyboard at Windows' login or lock screen, as the agent reads it from LogonUI (ADR-0145). A text box is
// an edit control other than the password box, as a user name box.
public enum LoginFocus: String, Codable, Hashable, Sendable, CaseIterable {
    case passwordBox, textBox, otherControl, nothing

    public static let maximumWait = Duration.seconds(10)
}

// A macOS guest's time zone and, with a user signed in, the account's languages, region and keyboard, as its agent's
// locale/get reads them in a new process; every string is the guest's (ADR-0102, ADR-0125).
public struct GuestLocaleState: Codable, Hashable, Sendable {
    public enum InputSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
        case layout, inputMethod, inputMode
    }

    // An IANA zone.
    public var timeZone: String
    public var user: String?
    // CFLocaleCopyPreferredLanguages and CFLocaleCopyCurrent's identifier.
    public var languages: [String]?
    public var locale: String?
    // The input source the account types through, and the layout its keys go through, also under an input method.
    public var inputSource: String?
    public var inputSourceKind: InputSourceKind?
    public var layout: String?
    // LMGetKbdType, and KBGetLayoutType's kind of it.
    public var keyboardType: Int?
    public var keyboardKind: MacKeyboardKind?

    public init(
        timeZone: String, user: String? = nil, languages: [String]? = nil, locale: String? = nil,
        inputSource: String? = nil, inputSourceKind: InputSourceKind? = nil, layout: String? = nil,
        keyboardType: Int? = nil, keyboardKind: MacKeyboardKind? = nil
    ) {
        self.timeZone = timeZone
        self.user = user
        self.languages = languages
        self.locale = locale
        self.inputSource = inputSource
        self.inputSourceKind = inputSourceKind
        self.layout = layout
        self.keyboardType = keyboardType
        self.keyboardKind = keyboardKind
    }

    // The bounds a reply must keep; past them the connection closes (ADR-0102).
    public static let maximumLanguages = 16
    public static let maximumLanguageBytes = 35
    public static let maximumLocaleBytes = 64
    public static let maximumTimeZoneBytes = 64
    public static let maximumIDBytes = 128
}

// locale/set's answer: what the guest reads now, and what it did not set because it lacks it.
public struct GuestLocaleSetting: Codable, Hashable, Sendable {
    public var state: GuestLocaleState
    public var notSet: MacOSLocale.NotSet

    public init(state: GuestLocaleState, notSet: MacOSLocale.NotSet = MacOSLocale.NotSet()) {
        self.state = state
        self.notSet = notSet
    }
}

public enum GuestDialog: String, Codable, Hashable, Sendable, CaseIterable {
    // Windows' User Account Control prompt.
    case elevation
    // macOS asking for an administrator's password. Its other prompts, as when an app asks to use protected
    // files, cannot be told apart from outside.
    case authorization
}

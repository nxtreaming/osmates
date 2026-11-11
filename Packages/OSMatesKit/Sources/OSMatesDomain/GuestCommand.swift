import Foundation

// The agent runs these arguments as given, never through a shell.
public struct GuestCommand: Codable, Hashable, Sendable {
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: String?
    public var user: String?
    public var standardInput: Data?
    public var timeout: Duration
    public var outputLimit: Int
    public var runsOnDesktop: Bool
    public var architecture: GuestArchitecture?

    public static let defaultTimeout = Duration.seconds(60)
    public static let maximumTimeout = Duration.seconds(60 * 60)
    public static let defaultOutputLimit = 64 * 1024
    public static let maximumOutputLimit = 256 * 1024

    public init(
        _ arguments: [String],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        user: String? = nil,
        standardInput: Data? = nil,
        timeout: Duration = Self.defaultTimeout,
        outputLimit: Int = Self.defaultOutputLimit,
        runsOnDesktop: Bool = false,
        architecture: GuestArchitecture? = nil
    ) {
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.user = user
        self.standardInput = standardInput
        self.timeout = timeout
        self.outputLimit = outputLimit
        self.runsOnDesktop = runsOnDesktop
        self.architecture = architecture
    }

    // A script as PowerShell's -EncodedCommand takes it, base64 of UTF-16LE, which no quoting in the guest can change.
    // Under -EncodedCommand Windows PowerShell writes progress records to standard error as CLIXML, so none is made.
    public static func powerShell(_ script: String, program: String = "powershell.exe") -> [String] {
        let quiet = "$ProgressPreference = 'SilentlyContinue'\n" + script
        let encoded = Data(quiet.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }).base64EncodedString()
        return [program, "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded]
    }

    public var process: GuestProcessRequest {
        GuestProcessRequest(
            arguments, environment: environment, workingDirectory: workingDirectory, user: user,
            takesInput: standardInput != nil, timeout: timeout, runsOnDesktop: runsOnDesktop,
            architecture: architecture)
    }
}

public struct GuestCommandResult: Codable, Hashable, Sendable {
    public var exitCode: Int32?
    public var signal: Int32?
    public var standardOutput: Data
    public var standardError: Data
    public var standardOutputTruncated: Bool
    public var standardErrorTruncated: Bool
    public var timedOut: Bool

    public init(
        exitCode: Int32?,
        signal: Int32? = nil,
        standardOutput: Data = Data(),
        standardError: Data = Data(),
        standardOutputTruncated: Bool = false,
        standardErrorTruncated: Bool = false,
        timedOut: Bool = false
    ) {
        self.exitCode = exitCode
        self.signal = signal
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.standardOutputTruncated = standardOutputTruncated
        self.standardErrorTruncated = standardErrorTruncated
        self.timedOut = timedOut
    }
}

public enum GuestFile {
    public static let maximumChunk = 512 * 1024
    // Chunks in flight at once, which hides each request's round trip through the daemon and the worker.
    public static let transferDepth = 4

    // The agent's working directory is not the user's, so paths must be absolute: POSIX ones, or Windows ones on a
    // drive or a share. The agent refuses one its own system does not take as absolute.
    public static func validate(path: String) throws {
        guard path.hasPrefix("/") || isWindowsPath(path) else { throw GuestRequestError.relativePath(path) }
        guard !path.contains("\0") else { throw GuestRequestError.nulCharacter(path) }
    }

    // C:\ or C:/, or \\server\share.
    public static func isWindowsPath(_ path: String) -> Bool {
        let characters = Array(path.prefix(3))
        if characters.count == 3, characters[0].isASCII, characters[0].isLetter, characters[1] == ":" {
            return characters[2] == "\\" || characters[2] == "/"
        }
        return path.hasPrefix("\\\\")
    }

    // A Windows path's components are separated by either slash.
    public static func separators(of path: String) -> Set<Character> {
        isWindowsPath(path) ? ["/", "\\"] : ["/"]
    }

    public static func lastComponent(of path: String) -> String {
        String(path.split(whereSeparator: separators(of: path).contains).last ?? "")
    }

    // The folder that holds the path's last component.
    public static func parent(of path: String) -> String {
        let separators = separators(of: path)
        var trimmed = Substring(path)
        while trimmed.count > 1, let last = trimmed.last, separators.contains(last) {
            trimmed = trimmed.dropLast()
        }
        guard let index = trimmed.lastIndex(where: separators.contains) else { return path }
        let parent = trimmed[...index]
        // The root keeps its separator: / or C:\.
        let isRoot = parent.count == 1 || parent.hasSuffix(":\\") || parent.hasSuffix(":/")
        return String(isRoot ? parent : parent.dropLast())
    }

    public static func appending(_ name: String, to folder: String) -> String {
        guard let last = folder.last, !separators(of: folder).contains(last) else { return folder + name }
        return folder + (isWindowsPath(folder) ? "\\" : "/") + name
    }

    public static func isFolder(_ path: String) -> Bool {
        path.last.map(separators(of: path).contains) ?? false
    }

    public static func validateRead(path: String, length: Int) throws {
        try validate(path: path)
        guard (1...maximumChunk).contains(length) else { throw GuestRequestError.invalidReadLength(length) }
    }
}

public struct GuestFileChunk: Codable, Hashable, Sendable {
    public var data: Data
    public var isEnd: Bool

    public init(data: Data, isEnd: Bool) {
        self.data = data
        self.isEnd = isEnd
    }
}

public struct GuestFileWrite: Codable, Hashable, Sendable {
    public var path: String
    public var offset: UInt64
    public var data: Data
    // Set on a file's first chunk only: it creates or empties the file.
    public var truncates: Bool
    public var mode: UInt16?
    public var owner: String?

    public init(
        path: String, offset: UInt64, data: Data, truncates: Bool, mode: UInt16? = nil, owner: String? = nil
    ) {
        self.path = path
        self.offset = offset
        self.data = data
        self.truncates = truncates
        self.mode = mode
        self.owner = owner
    }

    public func validate() throws {
        try GuestFile.validate(path: path)
        guard data.count <= GuestFile.maximumChunk else { throw GuestRequestError.chunkTooLarge(data.count) }
        if let mode, mode > 0o7777 { throw GuestRequestError.invalidMode(mode) }
        if let owner, owner.contains("\0") { throw GuestRequestError.nulCharacter(owner) }
    }
}

public enum GuestRequestError: Error, Equatable, Sendable {
    case noProgram
    case emptyUser
    case nulCharacter(String)
    case invalidVariable(String)
    case invalidTimeout(Duration)
    case relativePath(String)
    case chunkTooLarge(Int)
    case invalidReadLength(Int)
    case invalidMode(UInt16)
    case invalidProcess(String)
    case invalidWait(Duration)
    case invalidStage(offset: UInt64, total: UInt64)
    case invalidOffset(UInt64)
}

extension GuestRequestError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .noProgram:
            "The command has no program to run."
        case .emptyUser:
            "The account to run as has no name."
        case .nulCharacter(let text):
            "\"\(text.replacingOccurrences(of: "\0", with: "\\0"))\" contains a NUL character."
        case .invalidVariable(let name):
            "\"\(name)\" is not a valid environment variable name."
        case .invalidTimeout(let timeout):
            "The timeout must be more than zero and at most \(GuestCommand.maximumTimeout), not \(timeout)."
        case .relativePath(let path):
            "\"\(path)\" is not an absolute path."
        case .chunkTooLarge(let size):
            "A chunk can be at most \(GuestFile.maximumChunk) bytes, not \(size)."
        case .invalidReadLength(let length):
            "A read must ask for 1 to \(GuestFile.maximumChunk) bytes, not \(length)."
        case .invalidMode(let mode):
            "\(String(mode, radix: 8)) is not a valid file mode."
        case .invalidProcess(let process):
            "\"\(process)\" is not a guest process."
        case .invalidWait(let wait):
            "A wait must be between zero and \(GuestProcessLimits.maximumWait), not \(wait)."
        case .invalidOffset(let offset):
            "Input at \(offset) runs past the largest offset a program's input has."
        case .invalidStage(let offset, let total):
            "A chunk at \(offset) does not fit a stage of \(total) bytes, which is at most "
                + "\(ClipboardLimits.maximumStage)."
        }
    }
}

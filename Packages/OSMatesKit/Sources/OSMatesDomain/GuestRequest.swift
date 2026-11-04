import Foundation

// What a client asks of a running machine's guest agent, through osmatesd and the machine's worker (ADR-0016,
// ADR-0031).
public enum GuestRequest: Codable, Hashable, Sendable {
    // `id` is the host's for the program. A start sent `again` answers for the program started under the id and never
    // starts another, so a start whose answer was lost is asked again (ADR-0071).
    case startProcess(GuestProcessRequest, id: String, again: Bool)
    // `offset` is where the data's first byte sits in the program's input; the agent skips what it already took.
    case writeInput(process: String, data: Data, offset: UInt64, closing: Bool, wait: Duration)
    case readOutput(process: String, stream: GuestOutputStream, offset: UInt64, length: Int, wait: Duration)
    case waitForProcess(process: String, wait: Duration)
    case signalProcess(process: String, signal: GuestSignal)
    case releaseProcess(process: String)
    case readFile(path: String, offset: UInt64, length: Int)
    case writeFile(GuestFileWrite)
    case fileStatus(path: String)
    case fileDigest(path: String)
    case info
    case sessionState
    // Answers once Windows' password box has the keyboard, or after `wait` with what has it (ADR-0145).
    case loginFocus(wait: Duration)
    // The guest's clipboard, a part of it read in chunks, and what is staged in chunks and then set (ADR-0045).
    case clipboardState
    case readClipboard(part: ClipboardPart, sequence: UInt64, offset: UInt64, length: Int)
    case stageClipboard(stage: UInt64, offset: UInt64, total: UInt64, data: Data)
    case setClipboard(ClipboardSet)
    // The guest's controls, read by the worker in a mode or as changes (ADR-0142), and an action on one by ref
    // (ADR-0058).
    case accessibilityTree(AccessibilityReadRequest)
    case elementAction(ElementAction)

    // A process the guest ran before a pause goes on after it, so requests about it wait for the guest while the
    // machine is paused; every other request needs the guest now and is refused (ADR-0046). A start sent again is
    // about a program the first may have started (ADR-0071).
    public var continuesAProcess: Bool {
        switch self {
        case .writeInput, .readOutput, .waitForProcess, .signalProcess, .releaseProcess: true
        case .startProcess(_, _, let again): again
        case .readFile, .writeFile, .fileStatus, .fileDigest, .info, .sessionState, .loginFocus: false
        case .clipboardState, .readClipboard, .stageClipboard, .setClipboard: false
        case .accessibilityTree, .elementAction: false
        }
    }

    // Sent again, it does what it did the first time or what is left of it, so a follower asks again once a silent
    // agent answers. A signal is sent once (ADR-0071).
    public var isRepeatable: Bool {
        switch self {
        case .startProcess, .writeInput, .readOutput, .waitForProcess, .releaseProcess: true
        case .signalProcess, .readFile, .writeFile, .fileStatus, .fileDigest, .info, .sessionState, .loginFocus: false
        case .clipboardState, .readClipboard, .stageClipboard, .setClipboard: false
        case .accessibilityTree, .elementAction: false
        }
    }

    // A request that waits in the agent gets this much longer to answer.
    public static let waitMargin = Duration.seconds(10)
    // Windows scans a program it has not seen before it starts it, which took 24 seconds on Windows 11.
    public static let startDeadline = Duration.seconds(90)
    // Reading a large file through takes a while.
    public static let digestDeadline = Duration.seconds(300)

    // How long the agent has to answer once the worker sends the request: the waits the request asks for and the
    // agent's own work, a part of the clipboard or an accessibility tree read whole in chunks or twice.
    public var replyDeadline: Duration {
        switch self {
        case .startProcess: Self.startDeadline
        case .writeInput(_, _, _, _, let wait), .readOutput(_, _, _, _, let wait), .waitForProcess(_, let wait):
            wait + Self.waitMargin
        // The agent gives its helper 10 s to start and the wait plus 5 s to answer.
        case .loginFocus(let wait): wait + Self.waitMargin * 2
        case .fileDigest: Self.digestDeadline
        case .readClipboard, .setClipboard: .seconds(300)
        case .accessibilityTree(let request): (request.timeout + .seconds(15)) * 2
        case .elementAction(let action): action.timeout + .seconds(15)
        case .signalProcess, .releaseProcess, .readFile, .writeFile, .fileStatus, .info, .sessionState,
            .clipboardState, .stageClipboard:
            .seconds(30)
        }
    }

    // How long osmatesd waits for the worker's answer: the worker's wait for the agent, 10 s for a request that can
    // be sent again and an agent update's 3 minutes for another, then the reply's deadline and 10 s for the hops.
    public var answerBound: Duration {
        (isRepeatable ? GuestProcessLimits.maximumWait : .seconds(180)) + replyDeadline + .seconds(10)
    }

    public func validate() throws {
        switch self {
        case .startProcess(let request, let id, _):
            guard GuestProcessID.isAgentID(id) else { throw GuestRequestError.invalidProcess(id) }
            try request.validate()
        case .writeInput(let process, let data, let offset, _, let wait):
            try Self.check(process: process)
            guard data.count <= GuestProcessLimits.maximumChunk else {
                throw GuestRequestError.chunkTooLarge(data.count)
            }
            guard !offset.addingReportingOverflow(UInt64(data.count)).overflow else {
                throw GuestRequestError.invalidOffset(offset)
            }
            try Self.check(wait: wait)
        case .readOutput(let process, _, _, let length, let wait):
            try Self.check(process: process)
            guard (1...GuestProcessLimits.maximumChunk).contains(length) else {
                throw GuestRequestError.invalidReadLength(length)
            }
            try Self.check(wait: wait)
        case .waitForProcess(let process, let wait):
            try Self.check(process: process)
            try Self.check(wait: wait)
        case .signalProcess(let process, _), .releaseProcess(let process):
            try Self.check(process: process)
        case .readFile(let path, _, let length):
            try GuestFile.validateRead(path: path, length: length)
        case .writeFile(let chunk):
            try chunk.validate()
        case .fileStatus(let path), .fileDigest(let path):
            try GuestFile.validate(path: path)
        case .info, .sessionState, .clipboardState:
            break
        case .loginFocus(let wait):
            guard wait >= .zero, wait <= LoginFocus.maximumWait else { throw GuestRequestError.invalidWait(wait) }
        case .readClipboard(_, _, _, let length):
            guard (1...ClipboardLimits.maximumChunk).contains(length) else {
                throw GuestRequestError.invalidReadLength(length)
            }
        case .stageClipboard(_, let offset, let total, let data):
            guard data.count <= ClipboardLimits.maximumChunk else { throw GuestRequestError.chunkTooLarge(data.count) }
            let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
            guard total <= UInt64(ClipboardLimits.maximumStage), !overflow, end <= total, !data.isEmpty else {
                throw GuestRequestError.invalidStage(offset: offset, total: total)
            }
        case .setClipboard(let set):
            try set.validate()
        case .accessibilityTree(let request):
            try request.validate()
        case .elementAction(let action):
            try action.validate()
        }
    }

    private static func check(process: String) throws {
        guard process.isASCIIHex(count: 1...64, allowingUppercase: true) else {
            throw GuestRequestError.invalidProcess(process)
        }
    }

    private static func check(wait: Duration) throws {
        guard wait >= .zero, wait <= GuestProcessLimits.maximumWait else { throw GuestRequestError.invalidWait(wait) }
    }
}

public enum GuestReply: Codable, Hashable, Sendable {
    case process(GuestProcessStart)
    // The bytes the program's input took in all.
    case taken(UInt64)
    case output(GuestOutputChunk)
    case processState(GuestProcessState)
    case fileChunk(GuestFileChunk)
    case fileStatus(GuestFileStatus)
    case fileDigest(GuestFileDigest)
    case info(GuestInfo)
    case session(GuestSessionState)
    case loginFocus(LoginFocus)
    case clipboardState(GuestClipboardState)
    case clipboardChunk(ClipboardChunk)
    // The guest clipboard's sequence after a set.
    case clipboardSequence(UInt64)
    case accessibilityTree(AccessibilityRead)
    case elementAction(ElementActionResult)
    case done
}

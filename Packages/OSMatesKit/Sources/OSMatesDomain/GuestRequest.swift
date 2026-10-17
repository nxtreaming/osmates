import Foundation

// What a client asks of a running machine's guest agent, through osmatesd and the machine's worker (ADR-0016,
// ADR-0031).
public enum GuestRequest: Codable, Hashable, Sendable {
    case run(GuestCommand)
    case startProcess(GuestProcessRequest)
    case writeInput(process: String, data: Data, closing: Bool, wait: Duration)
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
    // The guest's clipboard, a part of it read in chunks, and what is staged in chunks and then set (ADR-0045).
    case clipboardState
    case readClipboard(part: ClipboardPart, sequence: UInt64, offset: UInt64, length: Int)
    case stageClipboard(stage: UInt64, offset: UInt64, total: UInt64, data: Data)
    case setClipboard(ClipboardSet)
    // The guest's controls, and an action on one by ref (ADR-0058).
    case accessibilityTree(AccessibilityTreeRequest)
    case elementAction(ElementAction)

    // A process the guest ran before a pause goes on after it, so requests about it wait for the guest while the
    // machine is paused; every other request needs the guest now and is refused (ADR-0046).
    public var continuesAProcess: Bool {
        switch self {
        case .writeInput, .readOutput, .waitForProcess, .signalProcess, .releaseProcess: true
        case .run, .startProcess, .readFile, .writeFile, .fileStatus, .fileDigest, .info, .sessionState: false
        case .clipboardState, .readClipboard, .stageClipboard, .setClipboard: false
        case .accessibilityTree, .elementAction: false
        }
    }

    public func validate() throws {
        switch self {
        case .run(let command):
            try command.validate()
        case .startProcess(let request):
            try request.validate()
        case .writeInput(let process, let data, _, let wait):
            try Self.check(process: process)
            guard data.count <= GuestProcessLimits.maximumChunk else {
                throw GuestRequestError.chunkTooLarge(data.count)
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
        guard !process.isEmpty, process.count <= 64, process.allSatisfy(\.isHexDigit) else {
            throw GuestRequestError.invalidProcess(process)
        }
    }

    private static func check(wait: Duration) throws {
        guard wait >= .zero, wait <= GuestProcessLimits.maximumWait else { throw GuestRequestError.invalidWait(wait) }
    }
}

public enum GuestReply: Codable, Hashable, Sendable {
    case commandResult(GuestCommandResult)
    case process(String)
    case accepted(Int)
    case output(GuestOutputChunk)
    case processState(GuestProcessState)
    case fileChunk(GuestFileChunk)
    case fileStatus(GuestFileStatus)
    case fileDigest(GuestFileDigest)
    case info(GuestInfo)
    case session(GuestSessionState)
    case clipboardState(GuestClipboardState)
    case clipboardChunk(ClipboardChunk)
    // The guest clipboard's sequence after a set.
    case clipboardSequence(UInt64)
    case accessibilityTree(AccessibilityTree)
    case elementAction(ElementActionResult)
    case done
}

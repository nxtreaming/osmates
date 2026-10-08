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
        case .info, .sessionState:
            break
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
    case done
}

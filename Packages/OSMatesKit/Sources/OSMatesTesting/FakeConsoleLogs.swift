import Foundation
import OSMatesApplication
import Synchronization

// Keeps what each log was given in memory, and splits it into lines as a log does.
public final class FakeConsoleLogs: ConsoleLogs {
    private let logs = Mutex<[URL: FakeConsoleLog]>([:])

    public init() {}

    public func open(_ url: URL, lines: @escaping @Sendable (String) -> Void) throws -> any ConsoleLog {
        let log = FakeConsoleLog(lines: lines)
        logs.withLock { $0[url] = log }
        return log
    }

    public func log(at url: URL) -> FakeConsoleLog? {
        logs.withLock { $0[url] }
    }
}

public final class FakeConsoleLog: ConsoleLog {
    private struct State {
        var bytes: [UInt8] = []
        var line: [UInt8] = []
        var isClosed = false
    }

    private let state = Mutex(State())
    private let lines: @Sendable (String) -> Void

    init(lines: @escaping @Sendable (String) -> Void) {
        self.lines = lines
    }

    public var bytes: Data {
        state.withLock { Data($0.bytes) }
    }

    public var isClosed: Bool {
        state.withLock { $0.isClosed }
    }

    public func append(_ bytes: UnsafeRawBufferPointer) {
        let complete = state.withLock { state -> [String] in
            guard !state.isClosed else { return [] }
            state.bytes.append(contentsOf: bytes)
            var complete: [String] = []
            for byte in bytes {
                if byte == 0x0A || byte == 0x0D {
                    if !state.line.isEmpty {
                        complete.append(String(decoding: state.line, as: UTF8.self))
                        state.line = []
                    }
                } else {
                    state.line.append(byte)
                }
            }
            return complete
        }
        for line in complete {
            lines(line)
        }
    }

    public func close(within limit: Duration) {
        state.withLock { $0.isClosed = true }
    }
}

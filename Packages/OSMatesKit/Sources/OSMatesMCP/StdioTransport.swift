import Dispatch
import Foundation
import OSMatesDomain

// Serves an MCP server on the process's standard input and output, one JSON-RPC message per line (the MCP stdio
// transport). Logs go to standard error, never standard output.
public enum StdioTransport {
    // Reads until the input ends; `handOver` execs the next build's server and returns only why it could not.
    public static func serve(
        input descriptor: Int32 = STDIN_FILENO,
        output: FileHandle = .standardOutput,
        resuming handoff: MCPHandoff? = nil,
        handOver: @escaping @Sendable (MCPHandoff) async -> String = { _ in "this server hands no session over" },
        _ makeServer: (@escaping @Sendable (JSONValue) async -> Void) -> MCPServer
    ) async throws {
        let output = Output(handle: output)
        let server = makeServer { message in await output.write(message) }
        let input = LineInput(descriptor: descriptor, unread: handoff?.unread ?? Data())
        if let handoff {
            await server.resume(handoff)
        }
        let handing = Task {
            await server.waitForHandoff()
            input.stopForHandoff()
        }
        input.start()
        // Only this loop hands lines to the server, so none is in between when the handoff is taken or replayed.
        while let next = await input.next() {
            switch next {
            case .line(let line):
                if !line.isEmpty {
                    await server.receive(line)
                }
            case .handoff:
                let unread = input.takeUnread()
                var state = await server.takeHandoff()
                state.unread += unread
                let reason = await handOver(state)
                await server.abandonHandoff(because: reason)
                input.start(unread: unread)
            }
        }
        handing.cancel()
        await server.finish()
    }

    // A message as one line's bytes: its keys in order, so the same answer is the same bytes in every process; DEL,
    // C1 and hidden characters as \u escapes, as JSONEncoder writes only C0 that way (ADR-0102).
    public static func encoded(_ message: JSONValue) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return (try? encoder.encode(message)).map(GuestText.escapedJSON)
    }

    // Writes whole messages, one at a time, so that concurrent responses never interleave.
    private actor Output {
        private let handle: FileHandle

        init(handle: FileHandle) {
            self.handle = handle
        }

        func write(_ message: JSONValue) {
            guard let data = StdioTransport.encoded(message) else { return }
            handle.write(data + Data("\n".utf8))
        }
    }
}

// Lines read with read(2) into a buffer of its own, which a handoff takes whole: what the process read and did not handle
// goes to the next one (ADR-0093 point 15).
final class LineInput: @unchecked Sendable {
    enum Next: Equatable {
        // Without its newline.
        case line(Data)
        // The reading stopped for a handoff; what was read and not taken stays for `takeUnread()`.
        case handoff
    }

    static let fileChunk = 1 << 16
    private static let newline = UInt8(ascii: "\n")

    // Sendable because its state is touched only on `queue`, and in deinit, when no other reference is left.
    let queue = DispatchQueue(label: "com.osmates.mcp.input")
    private let descriptor: Int32
    // kqueue never reports a regular file's end (kqueue(2) EVFILT_READ), so a file is read as lines are asked for.
    private let waitsForInput: Bool
    private var buffer: Data
    private var source: DispatchSourceRead?
    private var waiting: CheckedContinuation<Next?, Never>?
    private var reading = false
    private var ended = false
    private var handingOver = false

    init(descriptor: Int32, unread: Data = Data()) {
        self.descriptor = descriptor
        buffer = unread
        var status = stat()
        let kind = fstat(descriptor, &status) == 0 ? status.st_mode & S_IFMT : 0
        waitsForInput = kind == S_IFIFO || kind == S_IFSOCK || kind == S_IFCHR
    }

    // Only cancel is documented to stop a source's events.
    deinit {
        source?.cancel()
    }

    // A line, or the handoff once it was asked for; nil once the input ended and every line was taken.
    func next() async -> Next? {
        await withCheckedContinuation { continuation in
            queue.async {
                self.waiting = continuation
                self.deliver()
            }
        }
    }

    func start(unread: Data? = nil) {
        queue.sync {
            if let unread {
                buffer = unread + buffer
            }
            guard !reading, !ended else { return deliver() }
            reading = true
            if waitsForInput {
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.read(upTo: Int(self.source?.data ?? 1))
                    self.deliver()
                }
                self.source = source
                source.resume()
            }
            deliver()
        }
    }

    // No more is read, and the next `next()` answers `.handoff`.
    func stopForHandoff() {
        queue.sync {
            source?.cancel()
            source = nil
            reading = false
            handingOver = true
            deliver()
        }
    }

    func takeUnread() -> Data {
        queue.sync {
            defer { buffer = Data() }
            return buffer
        }
    }

    // No more than the source says is there, so that read(2) of a pipe never blocks.
    @discardableResult
    private func read(upTo count: Int) -> ArraySlice<UInt8> {
        var chunk = [UInt8](repeating: 0, count: min(max(count, 1), 1 << 20))
        let read = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if read > 0 {
            buffer.append(contentsOf: chunk.prefix(read))
            return chunk.prefix(read)
        }
        // Only the source says when to try again after EAGAIN.
        if read == 0 || (errno != EINTR && (errno != EAGAIN || !waitsForInput)) {
            ended = true
            reading = false
            source?.cancel()
            source = nil
        }
        return []
    }

    private func deliver() {
        guard let waiting else { return }
        if reading, !waitsForInput, !handingOver, !buffer.contains(Self.newline) {
            while !ended, !read(upTo: Self.fileChunk).contains(Self.newline) {}
        }
        if handingOver {
            handingOver = false
            self.waiting = nil
            waiting.resume(returning: .handoff)
        } else if let newline = buffer.firstIndex(of: Self.newline) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[buffer.index(after: newline)...])
            self.waiting = nil
            waiting.resume(returning: .line(Data(line)))
        } else if ended {
            let rest = buffer
            buffer = Data()
            self.waiting = nil
            waiting.resume(returning: rest.isEmpty ? nil : .line(rest))
        }
    }
}

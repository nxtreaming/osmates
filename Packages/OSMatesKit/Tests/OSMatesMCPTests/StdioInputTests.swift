import Darwin
import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesMCP

// Each test races its own deadline, as a read that ignores cancellation outlives the suite's time limit.
@Suite(.timeLimit(.minutes(1))) struct StdioInputTests {
    static func file(_ contents: Data) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-mcp-input-\(UUID().uuidString)")
        try contents.write(to: file)
        return file
    }

    // The reading keeps its handle, so a read left behind never meets the descriptor's next owner.
    static func lines(of handle: FileHandle) async -> [LineInput.Next?]? {
        let input = LineInput(descriptor: handle.fileDescriptor)
        input.start()
        return try? await withDeadline(.seconds(10)) {
            _ = handle
            var lines: [LineInput.Next?] = []
            while let next = await input.next() {
                lines.append(next)
            }
            return lines + [nil]
        }
    }

    static func next(_ input: LineInput) async throws -> LineInput.Next? {
        try await withDeadline(.seconds(10)) { await input.next() }
    }

    @Test func aRegularFileEndsAfterItsLastLine() async throws {
        let file = try Self.file(Data("first\nsecond\n\nlast".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)

        let lines = await Self.lines(of: handle)

        #expect(
            lines == [
                .line(Data("first".utf8)), .line(Data("second".utf8)), .line(Data()), .line(Data("last".utf8)), nil,
            ])
    }

    @Test func anEmptyFileAndDevNullEndAtOnce() async throws {
        let file = try Self.file(Data())
        defer { try? FileManager.default.removeItem(at: file) }

        for path in [file.path(percentEncoded: false), "/dev/null"] {
            let handle = try #require(FileHandle(forReadingAtPath: path))
            #expect(await Self.lines(of: handle) == [nil], "\(path)")
        }
    }

    @Test func aLineLongerThanOneReadOfAFileComesWhole() async throws {
        let long = Data(repeating: UInt8(ascii: "x"), count: LineInput.fileChunk * 3 + 5)
        let file = try Self.file(long + Data("\nnext\n".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)

        #expect(await Self.lines(of: handle) == [.line(long), .line(Data("next".utf8)), nil])
    }

    // The next process shares the file's offset, so it reads itself what this one had not read yet.
    @Test func aHandoffLeavesTheRestOfAFileToTheNextProcess() async throws {
        let file = try Self.file(Data("first\nsecond\nthird".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        let input = LineInput(descriptor: handle.fileDescriptor)
        input.start()

        #expect(try await Self.next(input) == .line(Data("first".utf8)))
        input.stopForHandoff()
        #expect(try await Self.next(input) == .handoff)
        let unread = input.takeUnread()

        #expect(unread + (try handle.readToEnd() ?? Data()) == Data("second\nthird".utf8))
    }

    // A terminal in canonical mode ends its input with its end-of-file character, Control-D by default (termios(4)).
    @Test func aTerminalEndsAtItsEndOfFileCharacter() async throws {
        let controller = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(controller >= 0)
        defer { close(controller) }
        try #require(grantpt(controller) == 0 && unlockpt(controller) == 0)
        let name = String(cString: try #require(ptsname(controller)))
        let terminal = open(name, O_RDWR | O_NOCTTY)
        try #require(terminal >= 0)
        defer { close(terminal) }
        var settings = termios()
        try #require(tcgetattr(terminal, &settings) == 0)
        let endOfFile = withUnsafeBytes(of: settings.c_cc) { $0[Int(VEOF)] }
        let input = LineInput(descriptor: terminal)
        input.start()

        let typed = Data("line\n".utf8) + Data([endOfFile])
        #expect(typed.withUnsafeBytes { write(controller, $0.baseAddress, $0.count) } == typed.count)

        #expect(try await Self.next(input) == .line(Data("line".utf8)))
        #expect(try await Self.next(input) == nil)
    }

    @Test func servesARegularFileAndReturnsAtItsEnd() async throws {
        let file = try Self.file(
            MCPSilentDaemonTests.lines([
                MCPSilentDaemonTests.discover(1),
                ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": ["_meta": Harness.modernMeta]],
            ]))
        defer { try? FileManager.default.removeItem(at: file) }
        let input = try FileHandle(forReadingFrom: file)
        let output = try AnswerFile()
        let writing = output.handle

        try await withDeadline(.seconds(10)) {
            try await StdioTransport.serve(input: input.fileDescriptor, output: writing) { send in
                MCPServer(
                    toolbox: HeldToolbox(), name: "osmates", version: "1.0", instructions: "Test server.", send: send)
            }
        }

        let answers = try output.answers()
        #expect(answers[1]?["result"]?["instructions"] == "Test server.", "\(answers)")
        #expect(answers[2]?["result"]?["tools"]?.arrayValue?.count == 1, "\(answers)")
    }
}

import Darwin
import Foundation
import OSMatesDomain

// A handed Windows ISO read through its descriptor, with pread only, in osmatesd's third child: its UDF volume, its
// sources\install.wim or install.esd and the image list. A fault there fails one inspection or creation; the parent
// decodes the child's line with WindowsMediaReading's checking decoder (ADR-0115).
public struct WindowsMediaReader: Sendable {
    public static let argument = "--read-windows-media"

    enum Mode: Sendable {
        case process(URL)
        // The child's work in this process, which tests use.
        case inProcess
    }

    let mode: Mode
    // What osmatesd allows before it runs its executable: none once an update replaced it (ADR-0093 point 5).
    private let allow: @Sendable () async throws -> Void

    public init(executable: URL, allow: @escaping @Sendable () async throws -> Void = {}) {
        mode = .process(executable)
        self.allow = allow
    }

    public static let inThisProcess = WindowsMediaReader(mode: .inProcess)

    init(mode: Mode, allow: @escaping @Sendable () async throws -> Void = {}) {
        self.mode = mode
        self.allow = allow
    }

    // The same executable and gate as the unpacker's.
    init(_ unpacker: ImageUnpacker) {
        switch unpacker.mode {
        case .process(let executable): self.init(mode: .process(executable), allow: unpacker.allow)
        case .inProcess: self.init(mode: .inProcess)
        }
    }

    // MARK: - The parent

    public func read(_ input: FileHandle) async throws -> WindowsMediaReading {
        switch mode {
        case .process(let executable):
            try await allow()
            let ran = try await ImageChild.run(
                executable, arguments: [Self.argument], input: input, name: "the Windows ISO's reader")
            guard let line = ran.line else { throw ImageError.windowsMediaUnread(ran.failure) }
            do {
                return try JSONDecoder().decode(WindowsMediaReading.self, from: line)
            } catch {
                throw ImageError.windowsMediaUnread("its reader printed a line OSMates does not take")
            }
        case .inProcess:
            let box = HandleBox(input)
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try Self.reading(box.handle) })
                }
            }
        }
    }

    static func reading(_ handle: FileHandle) throws -> WindowsMediaReading {
        let input = try ImageInput(handle)
        return WindowsMediaReading.read(size: input.size) { offset, count in try input.read(at: offset, count: count) }
    }

    // MARK: - The child

    // Reads standard input and prints one line; returns the exit status.
    public static func answer() -> Int32 {
        let reading: WindowsMediaReading
        do {
            reading = try Self.reading(FileHandle.standardInput)
        } catch {
            FileHandle.standardError.write(Data(String(describing: error).utf8))
            return EXIT_FAILURE
        }
        guard let line = try? JSONEncoder().encode(reading) else { return EXIT_FAILURE }
        FileHandle.standardOutput.write(line + Data("\n".utf8))
        if case .unsuitable(let problem) = reading {
            FileHandle.standardError.write(Data(String(describing: problem).utf8))
        }
        return EXIT_SUCCESS
    }
}

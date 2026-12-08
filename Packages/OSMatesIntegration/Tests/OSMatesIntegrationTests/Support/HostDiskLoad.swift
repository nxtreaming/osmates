import Darwin
import Foundation
import Synchronization

// The Mac's disk kept busy, as another project's builds keep it: four threads write 1 MiB blocks to files of their own
// in `folder`, each flushed with F_FULLFSYNC every 64 MiB and written over from its start past 2 GiB, until `stop`,
// which removes them (ADR-0073).
final class HostDiskLoad: Sendable {
    static let writers = 4
    static let fileLimit = 2 << 30

    private let isRunning = Atomic(true)
    private let finished = DispatchGroup()
    private let files: [URL]

    init(in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        files = (0..<Self.writers).map { folder.appending(path: "host-disk-load-\($0)-\(UUID().uuidString).bin") }
        for (index, file) in files.enumerated() {
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard descriptor >= 0 else { throw CommandFailure(command: "open \(file.path)", output: "\(errno)") }
            finished.enter()
            let thread = Thread { [self] in
                defer {
                    close(descriptor)
                    finished.leave()
                }
                let block = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: 1 << 20)
                var offset = 0
                while isRunning.load(ordering: .relaxed) {
                    let wrote = block.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, off_t(offset)) }
                    guard wrote > 0 else { return }
                    offset += wrote
                    if offset % (64 << 20) == 0 {
                        _ = fcntl(descriptor, F_FULLFSYNC)
                    }
                    if offset >= Self.fileLimit {
                        offset = 0
                    }
                }
            }
            thread.name = "Host disk load \(index)"
            thread.start()
        }
    }

    func stop() {
        isRunning.store(false, ordering: .relaxed)
        finished.wait()
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func during<T>(in folder: URL, _ body: () async throws -> T) async throws -> T {
        let load = try HostDiskLoad(in: folder)
        defer { load.stop() }
        return try await body()
    }
}

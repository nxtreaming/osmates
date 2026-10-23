import Foundation

// Runs share the user's osmatesd, its LaunchAgent and the library, so one runs at a time (ADR-0055). make holds the
// lock for its whole run and says so in OSMATES_INTEGRATION_LOCK; a test process started another way takes it here
// and keeps it until it exits, as make's lockf does, with flock(2) on the same file.
enum IntegrationLock {
    static let fileName = "com.osmates.OSMates.integration.lock"

    static func acquire() async throws {
        guard IntegrationEnvironment.setting("OSMATES_INTEGRATION_LOCK") == nil else { return }
        try await held.value
    }

    private static let held = Task { try await take() }

    private static func take() async throws {
        var directory = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &directory, directory.count) > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
        }
        let path =
            String(decoding: directory.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            + fileName
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let holder = (try? String(contentsOfFile: path, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let holding = holder.flatMap { $0.isEmpty ? nil : $0 } ?? "another process"
            // Unbuffered, before a wait that can be long.
            FileHandle.standardError.write(Data("Waiting for the integration run of \(holding).\n".utf8))
            // On a thread of its own, so that the wait holds none of the tests' threads.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                Thread {
                    if flock(descriptor, LOCK_EX) == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                    }
                }.start()
            }
        }
        let line = "\(IntegrationEnvironment.repository.path) pid \(getpid()) since \(Date.now.formatted(.iso8601))\n"
        ftruncate(descriptor, 0)
        _ = line.withCString { pwrite(descriptor, $0, strlen($0), 0) }
    }
}

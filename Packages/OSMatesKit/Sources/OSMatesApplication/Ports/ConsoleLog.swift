import Foundation

// A machine's serial console, written to its log off the guest's threads (ADR-0073).
public protocol ConsoleLog: Sendable {
    // Never waits for the file: the bytes go into memory, and what does not fit is dropped from the file, not from
    // the lines, which go to the log's `lines` on the caller's thread first.
    func append(_ bytes: UnsafeRawBufferPointer)
    // Writes what waits and closes the file, giving up after `limit`; it waits, so never on the main thread.
    func close(within limit: Duration)
}

extension ConsoleLog {
    // How long a machine that stopped waits for the rest of its console to reach the file.
    public func close() {
        close(within: .seconds(2))
    }
}

public protocol ConsoleLogs: Sendable {
    // Empties the file. `lines` gets each line the guest prints, split at CR and LF, at most a KiB of each.
    func open(_ url: URL, lines: @escaping @Sendable (String) -> Void) throws -> any ConsoleLog
}

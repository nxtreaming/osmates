import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

extension ConsolePrompts {
    // The framework reads the virtio console's input from a pipe (ADR-0156).
    convenience init(_ words: ConsoleInput, writingTo input: FileHandle) {
        // A write after the machine stopped fails rather than raise SIGPIPE, which would end the worker.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        self.init(words, type: { try? input.write(contentsOf: $0) }, close: { try? input.close() })
    }
}

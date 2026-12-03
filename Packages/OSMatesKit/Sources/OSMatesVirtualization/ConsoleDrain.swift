import Darwin
import Foundation
import OSMatesApplication

// The framework writes the guest's virtio console into a pipe, which this reads into the console log at user-initiated
// QoS, so that neither the framework nor Linux's hvc console, which waits for each write, waits for the Mac's disk
// (ADR-0073). `source` and `isEnded` are the queue's.
final class ConsoleDrain: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "com.osmates.virtualization.console", qos: .userInitiated)

    private let pipe: FileHandle
    private let log: any ConsoleLog
    private let prompts: ConsolePrompts?
    private var source: DispatchSourceRead?
    private var isEnded = false

    init(reading pipe: FileHandle, into log: any ConsoleLog, prompts: ConsolePrompts? = nil) {
        self.pipe = pipe
        self.log = log
        self.prompts = prompts
        let descriptor = pipe.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: Self.queue)
        source.setEventHandler { [weak self] in self?.drain() }
        self.source = source
        source.resume()
    }

    // Reads what the pipe holds, and stops at its end.
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while !isEnded {
            let count = buffer.withUnsafeMutableBytes { read(pipe.fileDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.withUnsafeBytes {
                    let read = UnsafeRawBufferPointer(rebasing: $0[..<count])
                    log.append(read)
                    prompts?.read(read)
                }
            } else if count < 0, errno == EINTR {
                continue
            } else {
                if count == 0 {
                    source?.cancel()
                    source = nil
                }
                return
            }
        }
    }

    // Once the machine has stopped: what is left goes to the log, which closes, and then `ended` runs.
    func end(then ended: @escaping @Sendable () -> Void) {
        Self.queue.async { [self] in
            guard !isEnded else { return ended() }
            drain()
            isEnded = true
            source?.cancel()
            source = nil
            log.close()
            prompts?.end()
            ended()
        }
    }
}

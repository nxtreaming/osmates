import Foundation
import OSMatesDomain
import Synchronization

// Types an installer's console input when its prompt shows, on either engine (ADR-0156, ADR-0173, ADR-0223). It reads
// the console's own output, not the log both consoles merge into, so that a prompt without a line end matches. Its
// queue types each reply, so that an engine may hand it output while it holds the lock its input takes.
public final class ConsolePrompts: Sendable {
    private let driver: Mutex<ConsoleInputDriver>
    private let queue = DispatchQueue(label: "com.osmates.console.prompts", qos: .userInitiated)
    private let type: @Sendable (Data) -> Void
    private let close: @Sendable () -> Void

    // `type` writes a reply into the console's input: a pipe on Apple Virtualization, the console device's receive queue
    // on the engine. `close` ends that input once the console has.
    public init(
        _ words: ConsoleInput, type: @escaping @Sendable (Data) -> Void, close: @escaping @Sendable () -> Void = {}
    ) {
        driver = Mutex(ConsoleInputDriver(words))
        self.type = type
        self.close = close
    }

    public var isDone: Bool {
        driver.withLock { $0.isDone }
    }

    // A UTF-8 sequence cut between reads spoils that character only; the prompts are ASCII.
    public func read(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty, !isDone else { return }
        let text = String(decoding: bytes, as: UTF8.self)
        queue.async { [self] in
            guard let reply = driver.withLock({ $0.isDone ? nil : $0.read(text) }) else { return }
            type(Data(reply.utf8))
        }
    }

    // After the replies already read.
    public func end() {
        queue.async { [close] in close() }
    }
}

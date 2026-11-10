import AppKit
import OSMatesApplication

// The Mac's displays changing, from NSApplication.didChangeScreenParametersNotification (ADR-0170). AppKit posts it
// on the main thread of a process that runs NSApplication, the worker.
public final class ScreenParameterChanges: HostScreenChanges, @unchecked Sendable {
    public let changes: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let center: NotificationCenter
    private let observer: any NSObjectProtocol

    public init(center: NotificationCenter = .default) {
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        (self.changes, self.continuation, self.center) = (changes, continuation, center)
        observer = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { _ in continuation.yield() }
    }

    deinit {
        center.removeObserver(observer)
        continuation.finish()
    }
}

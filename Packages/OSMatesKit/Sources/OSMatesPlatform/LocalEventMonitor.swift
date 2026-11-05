import AppKit

// A local event monitor whose owner's nil ends the event: `self?.handle(event) ?? event` passed it on (ADR-0048).
@MainActor
public final class LocalEventMonitor {
    public let answer: (NSEvent) -> NSEvent?
    private var token: Any?

    public init<Owner: AnyObject>(
        matching mask: NSEvent.EventTypeMask, owner: Owner, handle: @escaping @MainActor (Owner, NSEvent) -> NSEvent?
    ) {
        let answer: (NSEvent) -> NSEvent? = { [weak owner] event in
            guard let owner else { return event }
            return handle(owner, event)
        }
        self.answer = answer
        token = NSEvent.addLocalMonitorForEvents(matching: mask, handler: answer)
    }

    public func remove() {
        token.map(NSEvent.removeMonitor)
        token = nil
    }

    isolated deinit {
        remove()
    }
}

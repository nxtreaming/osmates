import Foundation

// What keeps an attachment working and must know when the device takes it: the filter's port takes over the filter
// only then, so a port made for an attachment the link drops never does.
public protocol NetworkAttachmentKeeper: AnyObject {
    @MainActor func attached()
}

// The only code that sets a running machine's network device's attachment (ADR-0086 decision 2). It holds whether
// the run is attached or detached on purpose, its binding, and a generation: a restore's link cycle and a join that
// waited assign only while the run is attached and the generation is the one they began with, so neither attaches a
// detached run. A detached run that joins a new network keeps its binding without attaching it. What kept an
// attachment the device no longer holds goes with it.
@MainActor
final class NetworkLink<Attachment: AnyObject> {
    struct Binding {
        // A new attachment of the binding's kind on its network, with what keeps it working; nil when the network
        // could not give one, as when vmnet refuses a new interface.
        var make: @MainActor () async -> (Attachment, AnyObject?)?
        // A vmnet network or the worker's filter cycle the link after a restore: the guest renews on the run's new
        // network (ADR-0078 point 4).
        var cyclesOnRestore: Bool
    }

    private let assign: @MainActor (Attachment?) -> Void
    private(set) var binding: Binding
    // What keeps the attachment on the device working, as the filter's socket pair and port; the device's first
    // attachment came with the machine's configuration.
    private var retained: AnyObject?
    private(set) var isDetached = false
    private var hasEnded = false
    private(set) var generation = 0
    private var pending: Task<Void, Never>?
    // The wait of a cycle or a join, on a clock tests move.
    private let pause: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(
        binding: Binding, retained: AnyObject?, clock: C = ContinuousClock(),
        assign: @escaping @MainActor (Attachment?) -> Void
    ) {
        self.binding = binding
        self.retained = retained
        self.assign = assign
        pause = { try await clock.sleep(for: $0) }
        (retained as? NetworkAttachmentKeeper)?.attached()
    }

    // The guest sees its link go down, and nothing waiting puts it back.
    func detach() {
        isDetached = true
        generation += 1
        pending?.cancel()
        pending = nil
        takeOff()
    }

    // osmatesd makes the run's shared network again: the link goes down, nothing waiting puts an attachment back, and
    // the binding goes with what it keeps of the old network, until a rejoin brings the new one (ADR-0078, amended
    // 2026-12-08). A detached run stays detached.
    func leave() {
        generation += 1
        pending?.cancel()
        pending = nil
        binding = Binding(make: { nil }, cyclesOnRestore: false)
        takeOff()
    }

    // A join or a cycle that waits would otherwise activate its filter port after the filter stopped.
    func end() {
        hasEnded = true
        generation += 1
        pending?.cancel()
        pending = nil
        retained = nil
    }

    // A new attachment of the run's kind from the current binding.
    func attach() async {
        guard isDetached, !hasEnded else { return }
        isDetached = false
        generation += 1
        let started = generation
        pending?.cancel()
        pending = nil
        guard let attachment = await binding.make() else { return }
        assign(after: started, attachment)
    }

    // After a restore: down now, up again with a new attachment after `interval`, once the guest runs.
    func cycle(after interval: Duration) {
        guard !isDetached, !hasEnded, binding.cyclesOnRestore else { return }
        generation += 1
        let started = generation
        takeOff()
        pending = Task { [weak self, pause] in
            try? await pause(interval)
            guard let self, !Task.isCancelled, let attachment = await self.binding.make() else { return }
            self.assign(after: started, attachment)
        }
    }

    // A join of the run's network, a new one after osmatesd restarted (ADR-0010, ADR-0109): down for `interval`, then
    // the new binding's attachment. A detached run keeps the binding for a later attach.
    func rejoin(_ binding: Binding, attachment: (Attachment, AnyObject?), after interval: Duration) async {
        self.binding = binding
        guard !isDetached, !hasEnded else { return }
        generation += 1
        let started = generation
        pending?.cancel()
        pending = nil
        takeOff()
        try? await pause(interval)
        assign(after: started, attachment)
    }

    // A disconnect the framework reports is a lost network only while the run is attached.
    var losesNetworkOnDisconnect: Bool {
        !isDetached
    }

    private func assign(after started: Int, _ attachment: (Attachment, AnyObject?)) {
        guard !isDetached, !hasEnded, generation == started else { return }
        put(attachment)
    }

    private func put(_ attachment: (Attachment, AnyObject?)) {
        (attachment.1 as? NetworkAttachmentKeeper)?.attached()
        assign(attachment.0)
        retained = attachment.1
    }

    private func takeOff() {
        assign(nil)
        retained = nil
    }
}

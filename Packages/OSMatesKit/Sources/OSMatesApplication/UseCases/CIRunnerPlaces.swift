import Foundation
import OSMatesDomain

// The macOS places the pools' slots share: Virtualization.framework runs two macOS machines at once on a Mac
// (ADR-0017). A slot of another system takes none. A freed place goes to the slot that waited longest.
public actor CIRunnerPlaces {
    private let macOS: Int
    private var held = 0
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    public init(macOS: Int = CIRunnerPool.macOSSlots) {
        self.macOS = macOS
    }

    public var macOSHeld: Int {
        held
    }

    public var macOSWaiting: Int {
        waiting.count
    }

    // Throws CancellationError for a slot cancelled while it waits, which then holds nothing.
    public func take(for system: GuestOperatingSystem) async throws {
        guard system == .macOS else { return }
        try Task.checkCancellation()
        if held < macOS {
            held += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
    }

    public func release(for system: GuestOperatingSystem) {
        guard system == .macOS, held > 0 else { return }
        if waiting.isEmpty {
            held -= 1
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func leave(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

import Foundation
import Synchronization

struct WeakPort {
    weak var port: Port?
}

// A link through the filter: frames from the guest are decided in a batch and go to `upstream` in the guest's order;
// reads give the filter's own frames first, then the network's it lets through. Writes to `upstream` go one at a time,
// from the guest's side and from the filter's queue alike. Until the filter makes it current, its generation matches
// none and it passes nothing.
final class Port: @unchecked Sendable {
    private weak var filter: EgressFilter?
    private let current = Atomic(-1)
    let upstream: FrameLink
    private let writes = NSLock()
    // In a struct: a Debug build re-wraps a closure that is a Mutex's whole value at each withLock.
    private let state = Mutex(State())

    private struct State {
        var handler: (@Sendable () -> Void)?
        var stopped = false
    }

    init(filter: EgressFilter, upstream: FrameLink) {
        self.filter = filter
        self.upstream = upstream
    }

    var generation: Int { current.load(ordering: .acquiring) }

    func begin(_ generation: Int) {
        current.store(generation, ordering: .releasing)
    }

    func fromGuest(_ frames: [UnsafeRawBufferPointer]) {
        guard let filter, !isStopped else { return }
        let (batch, notify) = filter.fromGuest(frames, generation: generation)
        if !batch.outputs.isEmpty {
            write(frames, batch)
        }
        if notify { notifyReadable() }
    }

    private func write(_ frames: [UnsafeRawBufferPointer], _ batch: EgressFilter.Batch) {
        guard !batch.replaced.isEmpty else {
            let outputs = batch.outputs.compactMap { output -> UnsafeRawBufferPointer? in
                if case .original(let index) = output { frames[index] } else { nil }
            }
            writes.withLock { upstream.write(outputs) }
            return
        }
        let size = batch.replaced.reduce(0) { $0 + $1.count }
        let scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: max(size, 1), alignment: 8)
        defer { scratch.deallocate() }
        var places: [UnsafeRawBufferPointer] = []
        var offset = 0
        for frame in batch.replaced {
            let place = UnsafeMutableRawBufferPointer(rebasing: scratch[offset..<(offset + frame.count)])
            frame.withUnsafeBytes { place.copyMemory(from: $0) }
            places.append(UnsafeRawBufferPointer(place))
            offset += frame.count
        }
        let outputs = batch.outputs.map { output -> UnsafeRawBufferPointer in
            switch output {
            case .original(let index): frames[index]
            case .replaced(let index): places[index]
            }
        }
        writes.withLock { upstream.write(outputs) }
    }

    // Frames the filter sends on itself: a hold let through, a RST to the far end.
    func writeUpstream(_ frames: [[UInt8]]) {
        guard !frames.isEmpty, !isStopped else { return }
        var batch = EgressFilter.Batch()
        for frame in frames { batch.add(frame) }
        write([], batch)
    }

    func toGuest(_ buffers: [UnsafeMutableRawBufferPointer]) -> [Int] {
        guard let filter, !isStopped, !buffers.isEmpty else { return [] }
        let own = filter.takeToGuest(generation: generation, room: buffers.count)
        var lengths: [Int] = []
        for (index, frame) in own.enumerated() {
            let length = min(frame.count, buffers[index].count)
            frame.withUnsafeBytes {
                buffers[index].copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[0..<length]))
            }
            lengths.append(length)
        }
        let rest = Array(buffers[own.count...])
        guard !rest.isEmpty else { return lengths }
        let read = upstream.read(rest)
        guard !read.isEmpty else { return lengths }
        return lengths + filter.fromNetwork(rest, lengths: read, generation: generation)
    }

    private var isStopped: Bool { state.withLock { $0.stopped } }

    func onReadable(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.handler = handler }
        upstream.onReadable(handler)
    }

    func notifyReadable() {
        guard let handler = state.withLock({ $0.handler }), let filter else { return }
        filter.queue.async(execute: handler)
    }

    func stop() {
        let wasStopped = state.withLock { state in
            defer { state.stopped = true }
            return state.stopped
        }
        guard !wasStopped else { return }
        upstream.onReadable(nil)
        writes.withLock { upstream.stop() }
    }
}

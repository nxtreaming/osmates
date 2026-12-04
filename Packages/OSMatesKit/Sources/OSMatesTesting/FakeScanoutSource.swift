import Darwin
import Foundation
import Metal
import OSMatesGPU
import OSMatesScanout
import Synchronization

// A GPU's scanout that draws and reads at once: presents signal their event unless a test holds them, reads give one
// pixel everywhere, and both fail while a test says.
public final class FakeScanoutSource: ScanoutSource, @unchecked Sendable {
    public struct State: Sendable {
        public var generation: UInt64 = 0
        // Each present's texture size, and each read's size.
        public var presents: [(width: Int, height: Int)] = []
        // Whether each present drew the guest's cursor in.
        public var presentedCursors: [Bool] = []
        public var reads: [(width: Int, height: Int)] = []
        public var failsPresents = false
        public var failsReads = false
        // Leaves a present's event unsignalled, as a GPU that lost the work would.
        public var holdsEvents = false
        // The B8G8R8A8 pixel every read gives.
        public var pixel: [UInt8] = [0x40, 0x80, 0xC0, 0xFF]
        // The virgl format of what the scanout shows, B8G8R8A8 by default.
        public var format: UInt32? = 1
        public var highDynamicRange = false
    }

    public let metalDevice: (any MTLDevice)?
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "com.osmates.testing.scanout")

    public init(metalDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) {
        self.metalDevice = metalDevice
    }

    public var current: State { state.withLock { $0 } }

    public func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    // Something new on the scanout.
    public func draw() {
        state.withLock { $0.generation += 1 }
    }

    public var generation: UInt64 { state.withLock { $0.generation } }

    public var scanoutFormat: UInt32? { state.withLock { $0.format } }

    public var highDynamicRange: Bool { state.withLock { $0.highDynamicRange } }

    public func present(
        into texture: any MTLTexture, signal event: any MTLSharedEvent, value: UInt64, cursor: Bool,
        done: @escaping @Sendable (Bool) -> Void
    ) {
        let (fails, holds) = state.withLock { state in
            if !state.failsPresents {
                state.presents.append((texture.width, texture.height))
                state.presentedCursors.append(cursor)
            }
            return (state.failsPresents, state.holdsEvents)
        }
        let target = Target(event: event)
        queue.async {
            guard !fails else { return done(false) }
            if !holds {
                target.event.signaledValue = value
            }
            done(true)
        }
    }

    public func read(width: Int, height: Int, done: @escaping @Sendable (GPUPixels?) -> Void) {
        let (fails, pixel) = state.withLock { state in
            if !state.failsReads {
                state.reads.append((width, height))
            }
            return (state.failsReads, state.pixel)
        }
        queue.async {
            guard !fails else { return done(nil) }
            var bytes = Data(count: width * height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                pixel.withUnsafeBytes { pattern in
                    guard let base = buffer.baseAddress, let pattern = pattern.baseAddress else { return }
                    memset_pattern4(base, pattern, buffer.count)
                }
            }
            done(GPUPixels(bytes: bytes, width: width, height: height))
        }
    }

    public func afterQueuedWork(_ done: @escaping @Sendable () -> Void) {
        queue.async(execute: done)
    }

    // Lets a test wait for the source's queue.
    public func settled() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

private struct Target: @unchecked Sendable {
    let event: any MTLSharedEvent
}

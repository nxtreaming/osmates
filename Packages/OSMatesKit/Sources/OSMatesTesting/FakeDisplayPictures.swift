import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A Dock tile's source (ADR-0009); a nil frame is Virtualization.framework's.
public final class FakeDisplayPictures: Sendable {
    private struct State {
        var frame: FrameID?
        var png = Data([1])
        var fails = false
        var sizes: [Int] = []
        var frameReads = 0
        var holdsFrames = false
        var holdsPictures = false
        var waitingFrames: [CheckedContinuation<Void, Never>] = []
        var waitingPictures: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    public init(frame: FrameID? = nil) {
        state = Mutex(State(frame: frame))
    }

    public func countedFrame() async -> FrameID? {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                state.frameReads += 1
                if state.holdsFrames { state.waitingFrames.append(continuation) }
                return state.holdsFrames
            }
            if !waits { continuation.resume() }
        }
        return state.withLock { $0.frame }
    }

    public func picture(maxPixelSize: Int) async throws -> Screenshot {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state in
                state.sizes.append(maxPixelSize)
                if state.holdsPictures { state.waitingPictures.append(continuation) }
                return state.holdsPictures
            }
            if !waits { continuation.resume() }
        }
        let (png, fails) = state.withLock { ($0.png, $0.fails) }
        if fails { throw ServiceError.displayNotDrawn("macOS draws nothing of the machine's window.") }
        return Screenshot(png: png, width: 256, height: 160)
    }

    public var pictureSizes: [Int] {
        state.withLock { $0.sizes }
    }

    public var frameReads: Int {
        state.withLock { $0.frameReads }
    }

    // A nil png keeps the pixels.
    public func show(frame: FrameID?, png: Data? = nil) {
        state.withLock { state in
            state.frame = frame
            if let png { state.png = png }
        }
    }

    public func show(png: Data) {
        state.withLock { $0.png = png }
    }

    public func failPictures(_ fails: Bool) {
        state.withLock { $0.fails = fails }
    }

    public func holdFrames() {
        state.withLock { $0.holdsFrames = true }
    }

    public func releaseFrames() {
        let waiting = state.withLock { state in
            state.holdsFrames = false
            defer { state.waitingFrames = [] }
            return state.waitingFrames
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public func holdPictures() {
        state.withLock { $0.holdsPictures = true }
    }

    public func releasePictures() {
        let waiting = state.withLock { state in
            state.holdsPictures = false
            defer { state.waitingPictures = [] }
            return state.waitingPictures
        }
        for continuation in waiting {
            continuation.resume()
        }
    }
}

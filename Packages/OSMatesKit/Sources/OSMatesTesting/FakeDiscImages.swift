import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Opens a disc's image as /dev/null, of the size scripted for its path, or refuses it as scripted; an open may wait
// until released, as one does while macOS asks the person about its folder (ADR-0152).
public final class FakeDiscImages: DiscImages {
    private struct Made {
        weak var disc: OpenedDisc?
    }

    private struct State {
        var sizes: [URL: UInt64] = [:]
        var refusals: [URL: DiscRefusal] = [:]
        var cloneRefusals: [URL: DiscRefusal] = [:]
        var opened: [(disc: URL, protected: [URL])] = []
        var made: [Made] = []
        var clones: [URL] = []
        var writesClones = false
        var heldOpens = 0
    }

    private let state = Mutex(State())
    private let opens = BlockingGate()

    public init() {}

    public func refuse(_ path: URL, _ refusal: DiscRefusal) {
        state.withLock { $0.refusals[path] = refusal }
    }

    // The clone of the disc opened from `path` fails, as one on another volume than the bundle's.
    public func refuseClone(of path: URL, _ refusal: DiscRefusal) {
        state.withLock { $0.cloneRefusals[path] = refusal }
    }

    // Clones are empty files in their folder, made as the real clone makes it; otherwise only their paths are made.
    public var writesClones: Bool {
        get { state.withLock { $0.writesClones } }
        set { state.withLock { $0.writesClones = newValue } }
    }

    // The discs opened so far that something still holds, whose descriptors are open.
    public var openDiscs: Int {
        state.withLock { $0.made.count { $0.disc != nil } }
    }

    // Opens wait until `holdsOpens` is false again.
    public var holdsOpens: Bool {
        get { opens.isHeld }
        set { opens.isHeld = newValue }
    }

    // Opens wait while `body` runs, and are released however it ends.
    public func withOpensHeld<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        holdsOpens = true
        defer { holdsOpens = false }
        return try await body()
    }

    public var heldOpens: Int {
        state.withLock { $0.heldOpens }
    }

    // Each open's path and the folders it was kept out of, in order.
    public var opened: [(disc: URL, protected: [URL])] {
        state.withLock { $0.opened }
    }

    public var clones: [URL] {
        state.withLock { $0.clones }
    }

    public func open(_ disc: URL, outside protected: [URL]) throws(DiscRefusal) -> OpenedDisc {
        if opens.isHeld {
            state.withLock { $0.heldOpens += 1 }
            let released = opens.pass()
            state.withLock { $0.heldOpens -= 1 }
            guard released else {
                throw .unreadable(HeldPastLimit(call: "An open of \(disc.lastPathComponent)").description)
            }
        }
        let (size, refusal) = state.withLock { state in
            state.opened.append((disc, protected))
            return (state.sizes[disc] ?? 2048, state.refusals[disc])
        }
        if let refusal { throw refusal }
        let descriptor = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .unreadable(String(cString: strerror(errno))) }
        let opened = OpenedDisc(descriptor: descriptor, size: size, path: disc)
        state.withLock { $0.made.append(Made(disc: opened)) }
        return opened
    }

    public func clone(_ disc: OpenedDisc, into folder: URL) throws(DiscRefusal) -> URL {
        let clone = folder.appending(path: disc.name)
        let (refusal, writes) = state.withLock { ($0.cloneRefusals[disc.path], $0.writesClones) }
        if let refusal { throw refusal }
        if writes {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: clone.path(percentEncoded: false), contents: nil) else {
                throw .unreadable("the clone could not be written")
            }
        }
        state.withLock { $0.clones.append(clone) }
        return clone
    }
}

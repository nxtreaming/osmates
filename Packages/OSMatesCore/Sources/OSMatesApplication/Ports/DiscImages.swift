import Foundation
import OSMatesDomain
import Synchronization

// Opens the image of a disc the person chose, at an insert and at every start, resume and memory revert, without
// following a link anywhere on its path, as the worker's only way to a disc (ADR-0152).
public protocol DiscImages: Sendable {
    // A regular file of at least one sector in whole 512-byte blocks, whose real path is neither inside nor holds one of
    // `protected`. Blocking: macOS may ask the person about the folder first.
    func open(_ disc: URL, outside protected: [URL]) throws(DiscRefusal) -> OpenedDisc
    // A clone of the very file `disc` has open, in `folder`, for Virtualization.framework, which opens an image only by
    // its URL. Another volume than the folder's is `otherVolume`.
    func clone(_ disc: OpenedDisc, into folder: URL) throws(DiscRefusal) -> URL
}

// The descriptor closes with the last holder, so that a read in flight keeps it open past an eject.
public final class OpenedDisc: Sendable {
    public let descriptor: Int32
    public let size: UInt64
    // The path the person chose, which config.json records.
    public let path: URL

    public init(descriptor: Int32, size: UInt64, path: URL) {
        self.descriptor = descriptor
        self.size = size
        self.path = path
    }

    deinit {
        close(descriptor)
    }

    public var name: String {
        DiscFile.name(of: path)
    }
}

// One open file: an event about a disc that left names the very one, which a disc of the same path inserted since is not.
extension OpenedDisc: Equatable {
    public static func == (lhs: OpenedDisc, rhs: OpenedDisc) -> Bool {
        lhs === rhs
    }
}

// A disc an engine readied for a drive before the drive's own disc goes, so that one it cannot take leaves that disc in:
// on Virtualization.framework its clone and device (ADR-0152).
public protocol PreparedDisc: Sendable {
    var opened: OpenedDisc { get }
    // Undoes the preparation of a disc that does not go in.
    func discard()
}

// What an engine that reads the opened descriptor itself prepares: nothing more.
public struct ReadyDisc: PreparedDisc {
    public let opened: OpenedDisc

    public init(_ opened: OpenedDisc) {
        self.opened = opened
    }

    public func discard() {}
}

// Not .global(), which starts nothing while every cooperative thread is busy.
private let discQueue = DispatchQueue(label: "com.osmates.disc-images", qos: .userInitiated, attributes: .concurrent)

// Blocking work on a disc, off the caller's thread, for at most `limit`, nil for as long as it takes. Nil once the limit
// passed; what the work makes later goes to `late`, which undoes it.
public func discWork<Value: Sendable>(
    within limit: Duration?, late: @escaping @Sendable (Value) -> Void = { _ in },
    _ work: @escaping @Sendable () throws(DiscRefusal) -> Value
) async -> Result<Value, DiscRefusal>? {
    let outcome = DiscOutcome<Value>()
    return await withCheckedContinuation { continuation in
        outcome.begin(continuation)
        discQueue.async {
            let result = Result { () throws(DiscRefusal) in try work() }
            if !outcome.finish(result), case .success(let value) = result {
                late(value)
            }
        }
        if let limit {
            discQueue.asyncAfter(deadline: .now() + limit.timeInterval) { _ = outcome.finish(nil) }
        }
    }
}

extension DiscImages {
    // An open that answers after `limit`, as after the person answered macOS's question, is closed then.
    public func open(_ disc: URL, outside protected: [URL], within limit: Duration?) async throws(DiscRefusal)
        -> OpenedDisc
    {
        let result = await discWork(within: limit) { () throws(DiscRefusal) in try open(disc, outside: protected) }
        guard let result else {
            throw .askingPermission(folder: disc.deletingLastPathComponent().lastPathComponent)
        }
        return try result.get()
    }
}

// The first of the work and the deadline answers.
private final class DiscOutcome<Value: Sendable>: Sendable {
    private let continuation = Mutex<CheckedContinuation<Result<Value, DiscRefusal>?, Never>?>(nil)

    func begin(_ waiting: CheckedContinuation<Result<Value, DiscRefusal>?, Never>) {
        continuation.withLock { $0 = waiting }
    }

    // False when the other answered first.
    func finish(_ result: Result<Value, DiscRefusal>?) -> Bool {
        let waiting = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: result)
        return waiting != nil
    }
}

extension Duration {
    fileprivate var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

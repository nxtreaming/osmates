import Foundation

// A link of Ethernet frames as closures, the shape of a vmnet interface and of the engine's link (ADR-0042): the
// filter's port takes one as its upstream and gives one to the guest's side. No module shares a protocol for it; the
// worker's NetworkBinder adapts closures (architecture rule 2).
public struct FrameLink: Sendable {
    // The largest frame `read` gives.
    public var maximumFrameSize: Int
    // Sends frames, which it reads only during the call.
    public var write: @Sendable ([UnsafeRawBufferPointer]) -> Void
    // Fills buffers of `maximumFrameSize` bytes with frames that wait, one a buffer, and returns their lengths.
    public var read: @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int]
    // Takes what to call while frames wait to be read; nil stops the calls.
    public var onReadable: @Sendable ((@Sendable () -> Void)?) -> Void
    public var stop: @Sendable () -> Void

    public init(
        maximumFrameSize: Int, write: @escaping @Sendable ([UnsafeRawBufferPointer]) -> Void,
        read: @escaping @Sendable ([UnsafeMutableRawBufferPointer]) -> [Int],
        onReadable: @escaping @Sendable ((@Sendable () -> Void)?) -> Void, stop: @escaping @Sendable () -> Void
    ) {
        self.maximumFrameSize = maximumFrameSize
        self.write = write
        self.read = read
        self.onReadable = onReadable
        self.stop = stop
    }
}

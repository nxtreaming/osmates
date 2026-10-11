import OSMatesDomain

// Never the content: macOS asks before an app reads it, so only the window's paste action does (ADR-0045).
public protocol HostPasteboard: Sendable {
    // For this Mac only, not the person's other devices. Returns the pasteboard's change count after the write.
    func write(_ content: ClipboardContent, concealed: Bool) async -> Int
    func clear() async -> Int
    // Grows at each new owner and tells nothing of the content, so the worker can tell it still owns the pasteboard.
    var changeCount: Int { get async }
}

// What the pasteboard held when the person pasted into the machine's window.
public struct PastedContent: Hashable, Sendable {
    public var content: ClipboardContent
    // Marked as a password manager marks what it copies.
    public var isConcealed: Bool
    public var changeCount: Int
    // What the read did not take, as an image whose size its header gives over the limits.
    public var leftOut: [ClipboardLeftOut]

    public init(content: ClipboardContent, isConcealed: Bool, changeCount: Int, leftOut: [ClipboardLeftOut] = []) {
        self.content = content
        self.isConcealed = isConcealed
        self.changeCount = changeCount
        self.leftOut = leftOut
    }
}

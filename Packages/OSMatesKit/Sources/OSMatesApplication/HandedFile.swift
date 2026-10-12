import Foundation

// A file a client opened for osmatesd, which reads it through the descriptor alone, and the name it shows the person
// (ADR-0047). Opening one is the client's adapter's.
public struct HandedFile: Sendable {
    public let handle: FileHandle
    public let name: String

    public init(handle: FileHandle, name: String) {
        self.handle = handle
        self.name = name
    }
}

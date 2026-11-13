import Foundation

// The machine's sealed security key file in its bundle, which a clone does not take and a delete removes at once
// (ADR-0199).
public protocol SecurityKeyStorage: Sendable {
    // Nil before the key's first start.
    func read() throws -> Data?
    func write(_ sealed: Data) throws
}

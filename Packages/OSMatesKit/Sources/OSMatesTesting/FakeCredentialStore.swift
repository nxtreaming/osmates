import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Keychain's credentials in memory, with what reached it: tests never touch a keychain.
public final class FakeCredentialStore: CredentialStore {
    public struct Refusal: Error, Hashable, Sendable {
        public init() {}
    }

    private struct State {
        var items: [CredentialID: (definition: CredentialDefinition, value: Data)] = [:]
        var valueReads: [CredentialID] = []
        var refuses = false
    }

    private let state = Mutex(State())

    public init() {}

    public var refuses: Bool {
        get { state.withLock { $0.refuses } }
        set { state.withLock { $0.refuses = newValue } }
    }

    // Every value it keeps, for tests that look for one where none may be.
    public var values: [CredentialID: Data] {
        state.withLock { $0.items.mapValues(\.value) }
    }

    public var valueReads: [CredentialID] {
        state.withLock { $0.valueReads }
    }

    public func definitions() async throws -> [CredentialDefinition] {
        try state.withLock { state in
            if state.refuses { throw Refusal() }
            return state.items.values.map(\.definition)
        }
    }

    public func save(_ definition: CredentialDefinition, value: Data?) async throws {
        try state.withLock { state in
            if state.refuses { throw Refusal() }
            guard let value = value ?? state.items[definition.id]?.value else { throw Refusal() }
            state.items[definition.id] = (definition, value)
        }
    }

    public func value(of credential: CredentialID) async throws -> Data? {
        try state.withLock { state in
            if state.refuses { throw Refusal() }
            state.valueReads.append(credential)
            return state.items[credential]?.value
        }
    }

    public func remove(_ credential: CredentialID) async throws {
        try state.withLock { state in
            if state.refuses { throw Refusal() }
            state.items[credential] = nil
        }
    }
}

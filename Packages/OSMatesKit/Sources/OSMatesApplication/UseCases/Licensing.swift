import Foundation
import OSMatesDomain

// The license file on this Mac, which only the app and the CLI read; osmatesd, the workers, the guest agent and the MCP
// server never do, and nothing changes with it (ADR-0095).
public struct Licensing: Sendable {
    private let store: any LicenseStore
    private let verifier: any LicenseVerifier

    public init(store: any LicenseStore, verifier: any LicenseVerifier) {
        self.store = store
        self.verifier = verifier
    }

    public func state(at date: Date) -> LicenseState {
        guard let stored = store.token() else { return LicenseState(isManaged: store.isManaged()) }
        do throws(LicenseError) {
            let license = try verifier.verify(Self.token(in: stored.value))
            return LicenseState(license: license, standing: license.standing(at: date), isManaged: stored.isManaged)
        } catch {
            return LicenseState(isManaged: stored.isManaged, problem: error)
        }
    }

    // A file that fails leaves the installed one, and so does an older file of the same license: a stale email opened
    // late. A newer file of it, or another license, replaces it.
    @discardableResult
    public func install(contents: Data) throws(LicenseError) -> License {
        guard contents.count <= LicenseFile.maximumSize else { throw .tooLarge }
        guard let text = String(data: contents, encoding: .utf8) else { throw .malformed }
        guard !store.isManaged() else { throw .managed }
        let token = Self.token(in: text)
        let license = try verifier.verify(token)
        if let stored = store.token(), let installed = try? verifier.verify(Self.token(in: stored.value)),
            installed.id == license.id, license.issuedAt < installed.issuedAt
        {
            throw .olderThanInstalled
        }
        try store.setToken(token)
        return license
    }

    public func remove() throws(LicenseError) {
        guard !store.isManaged() else { throw .managed }
        try store.setToken(nil)
    }

    // A file ends in a newline, and a profile's value pasted from one keeps it and may be indented.
    private static func token(in text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

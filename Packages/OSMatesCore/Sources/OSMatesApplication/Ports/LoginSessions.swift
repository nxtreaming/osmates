import OSMatesDomain

// The person's login session as the login job tells one from another, and its record of the last one it ran in
// (ADR-0123 point 4).
public protocol LoginSessions: Sendable {
    func current() throws -> LoginSession
    // Nil when there is no record or it cannot be read, which counts as another session.
    func recorded() -> LoginSession?
    func record(_ session: LoginSession) throws
}

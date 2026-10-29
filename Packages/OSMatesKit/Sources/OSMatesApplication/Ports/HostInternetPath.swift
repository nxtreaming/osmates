// The Mac's own network path, which a guest's network after a wake is judged against (ADR-0109).
public protocol HostInternetPath: Sendable {
    // How long the path has been usable without a change; nil while it is not. A usable path is a route, not an answer
    // from the internet.
    func steadiness() -> Duration?
}

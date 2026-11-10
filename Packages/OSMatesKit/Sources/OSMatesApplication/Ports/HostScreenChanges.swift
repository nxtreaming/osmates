// Each change of the Mac's displays: one connected or disconnected, rearranged or set to another resolution, the
// built-in one as a lid closes or opens with another display attached among them (ADR-0170).
public protocol HostScreenChanges: Sendable {
    var changes: AsyncStream<Void> { get }
}

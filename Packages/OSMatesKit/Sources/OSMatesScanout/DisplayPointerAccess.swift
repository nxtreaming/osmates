// Whether the guest takes the person's pointer through one of a machine's displays after the first: once its agent
// reported the desktop's layout, and not before it or on a desktop whose layout it can't read (ADR-0226).
public enum DisplayPointerAccess: Hashable, Sendable {
    case takes
    case waitsForAgent
    case desktopUnreadable
}

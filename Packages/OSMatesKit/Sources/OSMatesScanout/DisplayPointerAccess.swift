// Whether the guest takes the person's pointer through one of a machine's displays after the first: once its agent
// reported the desktop's layout, and not before it or on a desktop whose layout it can't read. On Apple Virtualization
// no display takes it before the agent opened its tablet (ADR-0175, ADR-0226).
public enum DisplayPointerAccess: Hashable, Sendable {
    case takes
    case waitsForAgent
    case everyDisplayWaitsForAgent
    case desktopUnreadable
}

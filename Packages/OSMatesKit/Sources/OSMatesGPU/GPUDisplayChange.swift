// What changed on a scanout, as the device tells the host on the renderer's thread.
public enum GPUDisplayChange: Equatable, Sendable {
    // The driver set the scanout up on a resource's rectangle; nil when it turned it off, the resource went or the
    // device reset.
    case scanout(GPUScanout?)
    // A flush of the scanout's resource: the guest drew on it.
    case flushed
    // The cursor's shape or place.
    case cursor
}

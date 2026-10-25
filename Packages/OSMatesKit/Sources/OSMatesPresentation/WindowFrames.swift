import CoreGraphics

// The lease's accessory must not shrink the machine's display, so the window grows instead (ADR-0077 point 12).
public enum WindowFrames {
    // `before` and `after` are the content's heights around the change, with the frame as it is.
    public static func keepingContent(of frame: CGRect, from before: CGFloat, to after: CGFloat, within screen: CGRect?)
        -> CGRect
    {
        var kept = frame
        kept.size.height = frame.height + (before - after)
        kept.origin.y = frame.maxY - kept.height
        guard let screen else { return kept }
        if kept.minY < screen.minY {
            kept.origin.y = min(screen.minY, screen.maxY - kept.height)
        }
        if kept.maxY > screen.maxY {
            kept.origin.y = screen.maxY - kept.height
        }
        return kept
    }
}

import Foundation
import OSMatesDomain

// One guest window as an app window shows it, which the worker hands its host (ADR-0249 point 8).
public struct AppWindowSpec: Hashable, Sendable {
    public var id: UInt64
    // Escaped and cut, as the Mac shows guest text.
    public var title: String
    // The guest window's outer rectangle, borders included.
    public var frame: MacRect
    // The part of the frame on the display, in the window's points from its bottom left.
    public var content: MacRect
    // That part in the display's pixels.
    public var crop: DisplayRect
    public var cornerRadius: Double
    public var canBecomeKey: Bool
    public var ignoresInput: Bool
    public var minimized: Bool
    public var ownedBy: UInt64
    // 0 in front, among the host's windows.
    public var order: Int
    // The guest raised it on its own: it comes to the front of its app's windows now.
    public var front: Bool
    // In the Window and Dock menus.
    public var listed: Bool

    public init(
        id: UInt64, title: String, frame: MacRect, content: MacRect, crop: DisplayRect, cornerRadius: Double,
        canBecomeKey: Bool, ignoresInput: Bool, minimized: Bool, ownedBy: UInt64, order: Int, front: Bool, listed: Bool
    ) {
        self.id = id
        self.title = title
        self.frame = frame
        self.content = content
        self.crop = crop
        self.cornerRadius = cornerRadius
        self.canBecomeKey = canBecomeKey
        self.ignoresInput = ignoresInput
        self.minimized = minimized
        self.ownedBy = ownedBy
        self.order = order
        self.front = front
        self.listed = listed
    }
}

// What a host says of one of its app windows (ADR-0249 point 9).
public struct AppWindowReport: Hashable, Sendable {
    public var id: UInt64
    public var windowNumber: Int
    public var isKey: Bool
    public var isMain: Bool
    public var isMiniaturized: Bool
    public var isVisible: Bool
    // Only when the Mac changed the frame itself, as window tiling does.
    public var frame: MacRect?

    public init(
        id: UInt64, windowNumber: Int, isKey: Bool = false, isMain: Bool = false, isMiniaturized: Bool = false,
        isVisible: Bool = true, frame: MacRect? = nil
    ) {
        self.id = id
        self.windowNumber = windowNumber
        self.isKey = isKey
        self.isMain = isMain
        self.isMiniaturized = isMiniaturized
        self.isVisible = isVisible
        self.frame = frame
    }
}

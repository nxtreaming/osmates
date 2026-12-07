import Foundation

// What the guest's window at a drop's point did with the files (ADR-0043).
public enum DropEffect: String, Codable, Hashable, Sendable {
    case none, copy, move, link
}

// A file of the drag the person carried off a Windows guest's window, as the guest's agent measured it (ADR-0043).
public struct GuestDraggedFile: Codable, Hashable, Sendable {
    public var path: String
    public var isFolder: Bool
    // It and what a folder holds, and the bytes of its files; a walk stops past the clipboard's limits.
    public var count: Int
    public var bytes: UInt64

    public init(path: String, isFolder: Bool, count: Int, bytes: UInt64) {
        self.path = path
        self.isFolder = isFolder
        self.count = count
        self.bytes = bytes
    }
}

// A file the person drags from a Windows guest to the Mac (ADR-0043).
public struct DraggedFile: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        // In a share: the Mac's own file.
        case mac(path: String)
        // Copied from the guest when the person drops it.
        case guest(GuestDraggedFile)
    }

    // As the Mac names it.
    public var name: String
    public var isFolder: Bool
    public var source: Source

    public init(name: String, isFolder: Bool, source: Source) {
        self.name = name
        self.isFolder = isFolder
        self.source = source
    }
}

// Which guests take files dragged across their window, and so have the per-machine switch (ADR-0043, ADR-0243).
public enum DragAndDrop {
    public static func takesFiles(_ system: GuestOperatingSystem) -> Bool {
        system == .windows || system == .macOS
    }
}

public enum DragAndDropError: Error, Hashable, Sendable, CustomStringConvertible {
    case notOnThisGuest(GuestOperatingSystem?)
    case off(machine: String)

    public var description: String {
        switch self {
        case .notOnThisGuest:
            "Only Windows and macOS guests take files dragged across their window."
        case .off(let machine):
            "Drag and drop is off for \(machine). Turn it on in its Sharing settings or with "
                + "`osmates vm set \(machine) --drag-and-drop`."
        }
    }
}

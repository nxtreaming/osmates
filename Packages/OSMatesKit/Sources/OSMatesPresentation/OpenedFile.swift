import Foundation
import OSMatesApplication
import OSMatesDomain

// A file opened with OSMates or dropped on it, which the creator takes (ADR-0122).
public struct OpenedFile: Identifiable, Sendable {
    public enum Content: Sendable {
        // Opened only for a kind the surface takes, told by its type; the app reads none of its bytes.
        case installationFile(HandedFile, InstallationFileKind)
        // Another app's machine, a folder, a package or a disk file, walked without following a link, and where it
        // is (ADR-0117).
        case machine(HandedSource, URL)
        case otherKind
        case unreadable(any Error)
    }

    public let id = UUID()
    public var name: String
    public var content: Content

    public init(name: String, content: Content) {
        self.name = name
        self.content = content
    }

    public var installationKind: InstallationFileKind? {
        switch content {
        case .installationFile(_, let kind): kind
        case .machine: .machine
        case .otherKind, .unreadable: nil
        }
    }
}

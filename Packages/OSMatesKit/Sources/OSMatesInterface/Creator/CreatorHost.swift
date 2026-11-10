import Foundation
import OSMatesDomain
import OSMatesPresentation

// The creator's views read and write no file: the app opens each one for osmatesd (ADR-0047, ADR-0122).
public struct CreatorHost {
    public struct Screen: Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var backingScale: Int

        public init(width: Int, height: Int, backingScale: Int) {
            self.width = width
            self.height = height
            self.backingScale = backingScale
        }
    }

    public var opened: @MainActor (URL, [InstallationFileKind]) -> OpenedFile
    // Takes folders and packages as they are (ADR-0117).
    public var chooseMachine: @MainActor (@escaping @MainActor (URL) -> Void) -> Void
    public var publicKey: @MainActor (URL) -> String?
    // A user-data file's bytes, or nil for one larger than any user-data's gzip, refused before it is read.
    public var userData: @MainActor (URL) throws -> Data?
    public var savePreparationDisc: @MainActor () -> Void
    public var screen: Screen?
    // Debug builds log each drop for the UI tests (ADR-0047 point 16).
    public var tookDrop: @MainActor ([URL], String) -> Void

    public init(
        opened: @escaping @MainActor (URL, [InstallationFileKind]) -> OpenedFile,
        chooseMachine: @escaping @MainActor (@escaping @MainActor (URL) -> Void) -> Void,
        publicKey: @escaping @MainActor (URL) -> String?,
        userData: @escaping @MainActor (URL) throws -> Data? = { _ in nil },
        savePreparationDisc: @escaping @MainActor () -> Void, screen: Screen? = nil,
        tookDrop: @escaping @MainActor ([URL], String) -> Void = { _, _ in }
    ) {
        self.opened = opened
        self.chooseMachine = chooseMachine
        self.publicKey = publicKey
        self.userData = userData
        self.savePreparationDisc = savePreparationDisc
        self.screen = screen
        self.tookDrop = tookDrop
    }
}

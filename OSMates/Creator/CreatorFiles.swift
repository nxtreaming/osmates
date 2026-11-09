import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation

extension CreatorHost {
    @MainActor
    static func app(for creator: MachineCreatorModel) -> CreatorHost {
        let screen = NSScreen.main.map {
            Screen(width: Int($0.frame.width), height: Int($0.frame.height), backingScale: Int($0.backingScaleFactor))
        }
        return CreatorHost(
            opened: { ChosenFiles.opened($0, as: $1) },
            chooseMachine: { ImportPanel.choose($0) },
            publicKey: PublicKeys.read,
            userData: UserDataFiles.read,
            savePreparationDisc: { savePreparationDisc(creator) },
            screen: screen,
            tookDrop: { urls, target in
                #if DEBUG
                    DropLog.took(urls, at: target)
                #endif
            })
    }

    // A failed write leaves the file the person chose as it was.
    @MainActor
    private static func savePreparationDisc(_ creator: MachineCreatorModel) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AgentDisc.defaultSaveName
        panel.allowedContentTypes = [ChosenFiles.iso]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let staged: StagedFile
        do {
            staged = try StagedFile(replacing: url)
        } catch {
            creator.failure = error
            return
        }
        Task {
            guard await creator.savePreparationDisc(to: staged.handle) else {
                staged.discard()
                return
            }
            do {
                try staged.commit()
            } catch {
                creator.failure = error
            }
        }
    }
}

// A user-data file the person chose, read only when no larger than any user-data's gzip.
enum UserDataFiles {
    static func read(_ url: URL) throws -> Data? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= GuestUserData.largestFile else { return nil }
        return try Data(contentsOf: url)
    }
}

// An open panel that takes folders, packages and files, and does not open a package as a folder.
enum ImportPanel {
    @MainActor
    static func choose(_ chosen: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose the machine's folder, or one of its disk files.")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen(url)
    }
}

// The app is not sandboxed: a plain bookmark of where an import's source was, by its creation, which opens again
// without following a link inside the folder as the panel's choice did (ADR-0117).
@MainActor
final class BookmarkedImportSources: ImportSources {
    private static let prefix = "ImportSource."
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func keep(_ location: URL, for creation: VirtualMachineID) {
        defaults.set(try? location.bookmarkData(), forKey: Self.prefix + creation.description)
    }

    func reopen(_ creation: VirtualMachineID) -> HandedSource? {
        guard let data = defaults.data(forKey: Self.prefix + creation.description) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        return try? ChosenFiles.openSource(url)
    }

    func forget(besides creations: Set<VirtualMachineID>) {
        let kept = Set(creations.map { Self.prefix + $0.description })
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) && !kept.contains(key) {
            defaults.removeObject(forKey: key)
        }
    }
}

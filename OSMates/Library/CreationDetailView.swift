import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesXPC
import SwiftUI
import UniformTypeIdentifiers

// A machine being made, over the library model; the app runs the panels its file needs (ADR-0122, ADR-0155).
struct LibraryCreationDetail: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry
    @State private var choosesFile = false

    var body: some View {
        CreationDetail(
            item, thumbnail: model.thumbnails[item.id], refusal: model.droppedFileRefusal(of: item),
            startsWhenReady: model.startsWhenCreated(item.name), layoutNames: model.keyboardLayoutNames
        )
        .environment(\.overviewHandlers, handlers)
        .task(id: item.id) { await model.loadKeyboardLayoutNames() }
        // A resume the library's alert asked for opens the panel here, and so does an import's without a source.
        .onChange(of: model.fileRequest, initial: true) { _, request in
            guard request == item.id else { return }
            model.fileRequestTaken()
            if item.neededFileKind == .machine {
                ImportPanel.choose { url in
                    let opened = ChosenFiles.opened(url, as: [.machine])
                    Task { await model.resume(item, dropped: opened) }
                }
            } else {
                choosesFile = true
            }
        }
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: [fileType]) { result in
            guard case .success(let url) = result else { return }
            do {
                let file = try ChosenFiles.open(url)
                Task { await model.resume(item, media: HandedSource(file)) }
            } catch {
                model.report(.resume, machine: item.name, error: error)
            }
        }
    }

    private var handlers: OverviewHandlers {
        OverviewHandlers(
            chooseFile: { item in
                // An import hands its source again from where it was kept, or asks for it in a panel (ADR-0117).
                if item.neededFileKind == .machine {
                    Task { await model.resumeImport(item) }
                } else {
                    choosesFile = true
                }
            },
            dropFile: { url, item in
                guard let kind = item.neededFileKind else { return }
                let dropped = ChosenFiles.opened(url, as: [kind])
                Task { await model.resume(item, dropped: dropped) }
            },
            tookDrop: { urls, target in
                #if DEBUG
                    DropLog.took(urls, at: target)
                #endif
            })
    }

    private var fileType: UTType {
        item.neededFileKind.map(ChosenFiles.type(of:)) ?? .data
    }
}

// A file chosen in an open panel, dropped or opened with OSMates, opened for osmatesd, which reads it through the
// descriptor (ADR-0047).
enum ChosenFiles {
    // Types the app imports in its Info.plist, as their exporters declare them (ADR-0122).
    static var iso: UTType { UTType(importedAs: "public.iso-image") }
    static var ipsw: UTType { UTType(importedAs: "com.apple.itunes.ipsw") }

    static func type(of kind: InstallationFileKind) -> UTType {
        switch kind {
        case .iso: iso
        case .ipsw: ipsw
        case .diskImage: .data
        case .machine: .item
        }
    }

    static func open(_ url: URL) throws -> HandedFile {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        return try HandedFiles.open(url)
    }

    // Opened only for a file of these kinds, told by its type once an alias or a symlink is followed, as the open
    // panel does; the app reads none of its bytes (ADR-0122). Another app's machine is a folder, a package or a file
    // an import reads, or anything where only a machine is taken, as the import's panel takes; the link the person
    // dropped is followed, and none inside the folder (ADR-0117).
    static func opened(_ url: URL, as kinds: [InstallationFileKind] = [.iso, .ipsw, .machine]) -> OpenedFile {
        let url = HandedFiles.resolved(url)
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        let files = kinds.filter { $0 != .machine }
        if let kind = files.first(where: { type?.conforms(to: Self.type(of: $0)) == true }) {
            return OpenedFile(url, content: { .installationFile(try open(url), kind) })
        }
        if kinds.contains(.machine),
            files.isEmpty || type?.conforms(to: .directory) == true || HandedFiles.isImported(url.lastPathComponent)
        {
            return OpenedFile(url, content: { .machine(try openSource(url), url) })
        }
        return OpenedFile(name: url.lastPathComponent, content: .otherKind)
    }

    static func openSource(_ url: URL) throws -> HandedSource {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        return try HandedFiles.openSource(url)
    }
}

extension OpenedFile {
    fileprivate init(_ url: URL, content: () throws -> Content) {
        do {
            self.init(name: url.lastPathComponent, content: try content())
        } catch {
            self.init(name: url.lastPathComponent, content: .unreadable(error))
        }
    }
}

extension DropConfiguration {
    static var oneFile: DropConfiguration {
        var configuration = DropConfiguration(operation: .copy)
        configuration.acceptedItemCount = 1
        return configuration
    }
}

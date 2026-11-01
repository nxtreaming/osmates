import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesXPC
import SwiftUI
import UniformTypeIdentifiers

// A machine being made: what it does now, and Stop, Resume and Delete.
struct CreationDetailView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(\.openURL) private var openURL
    let item: LibraryEntry
    @State private var choosesFile = false

    var body: some View {
        Form {
            Section {
                if item.showsLiveScreen {
                    ThumbnailView(item: item, thumbnail: model.thumbnails[item.id], maxPixelSize: 960)
                        .frame(maxWidth: 560)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                LabeledContent("System", value: item.systemTitle ?? CreationText.system(item.system))
                if let progress = item.progress {
                    VStack(alignment: .leading, spacing: 6) {
                        if let fraction = progress.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                        }
                        Text(CreationText.progress(progress, system: item.system))
                            .foregroundStyle(.secondary)
                        if let started = item.creation?.startedAt {
                            Text("Started \(started, style: .relative) ago")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("creation.progress")
                }
                if let reason = item.installationPause {
                    Label(reason, systemImage: "pause.circle")
                        .foregroundStyle(.secondary)
                }
                // The welcome's first machine (ADR-0106).
                if item.canCancel, model.startsWhenCreated(item.name) {
                    Label("Starts when it's ready, while OSMates is open.", systemImage: "play.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("creation.startsWhenReady")
                }
                if case .interrupted(let interruption) = item.state {
                    Label(CreationText.interruption(interruption), systemImage: "exclamationmark.triangle")
                        .accessibilityIdentifier("creation.interruption")
                }
                if let refusal = model.droppedFileRefusal(of: item) {
                    Label(refusal.description, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("creation.droppedFile")
                }
            }
            if let setup = item.creation?.windowsSetup {
                WindowsSetupSection(setup: setup)
            }
            if let locale = item.creation?.macOSLocale {
                MacOSLocaleSection(locale: locale)
            }
            if let request = item.creation?.request {
                Section("Resources") {
                    LabeledContent("CPUs", value: request.cpuCount.formatted())
                    LabeledContent("Memory", value: CreationText.size(request.memorySize))
                    LabeledContent("Disk", value: CreationText.size(request.diskSize))
                    LabeledContent("Display", value: CreationText.display(item.display))
                    if let url = item.creation?.request.imageURL {
                        LabeledContent("Image") {
                            Text(verbatim: ImageURL.shown(url))
                                .textSelection(.enabled)
                        }
                    } else if let file = item.creation?.installationFile {
                        if item.creation?.request.image == MachineTemplate.linuxImage.id {
                            LabeledContent("Image", value: file.name)
                        } else {
                            LabeledContent("Installation File", value: file.name)
                        }
                    }
                }
            }
            Section {
                HStack {
                    if item.canCancel {
                        Button("Stop Creating") { Task { await Confirmation.cancel(item, in: model) } }
                            .accessibilityIdentifier("creation.stop")
                    }
                    // A refused file's creation waits for the right one, with the page to get it (ADR-0104).
                    if let page = item.failurePage {
                        Button("Open Download Page") { openURL(page.url) }
                            .accessibilityIdentifier("creation.downloadPage")
                    }
                    if item.canResume {
                        Button(item.needsInstallationFile ? "Choose the File and Resume…" : "Resume") {
                            if item.needsInstallationFile {
                                chooseFile()
                            } else {
                                Task { await model.resume(item) }
                            }
                        }
                        .accessibilityIdentifier("creation.resume")
                    }
                    Spacer()
                    if item.canDelete {
                        Button("Delete…") { Task { await Confirmation.delete(item, in: model) } }
                            .accessibilityIdentifier("creation.delete")
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Takes the drop before the library's, which would open a creator (ADR-0122).
        .dropDestination(for: URL.self, isEnabled: item.needsInstallationFile) { urls, _ in
            guard let url = urls.first(where: \.isFileURL), let kind = item.neededFileKind else { return }
            let dropped = ChosenFiles.opened(url, as: [kind])
            Task { await model.resume(item, dropped: dropped) }
        }
        .dropConfiguration { _ in .oneFile }
        .navigationTitle(item.name)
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

    // An import hands its source again from where it was kept, or asks for it in a panel (ADR-0117).
    private func chooseFile() {
        if item.neededFileKind == .machine {
            Task { await model.resumeImport(item) }
        } else {
            choosesFile = true
        }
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

// What a macOS set-up set or sets, with this Mac's names for its layouts and region (ADR-0125).
struct MacOSLocaleSection: View {
    @Environment(LibraryModel.self) private var library
    let locale: MacOSLocale

    var body: some View {
        let names = library.keyboardLayoutNames
        Section("Language & Region") {
            LabeledContent(
                "Languages", value: locale.languages.map(CreationText.language).formatted(.list(type: .and)))
            LabeledContent("Region", value: CreationText.region(locale.locale))
            LabeledContent("Time Zone", value: locale.timeZone)
            LabeledContent(
                "Keyboard",
                value: locale.keyboardLayouts.map { names[$0] ?? $0 }.formatted(.list(type: .and)))
            if let notSet = locale.notSet, !notSet.isEmpty {
                Text(verbatim: CreationText.notSet(notSet, names: names))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .task { await library.loadKeyboardLayoutNames() }
    }
}

// What a Windows machine installs, as osmatesd resolved it when the creation began (ADR-0115).
struct WindowsSetupSection: View {
    let setup: WindowsSetup

    var body: some View {
        Section("Windows") {
            LabeledContent("Edition", value: setup.editionName)
            if setup.isUpgrade {
                Text("Windows 11 Pro installs, and its first sign-in upgrades it with Microsoft's setup key.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Language", value: CreationText.language(setup.language))
            LabeledContent("Region", value: CreationText.region(setup.region))
            LabeledContent(
                "Keyboards",
                value: CreationText.keyboards(
                    setup.keyboards.compactMap {
                        WindowsKeyboards.keyboard(WindowsKeyboards.keyboardIdentifier(of: $0))
                    }))
            LabeledContent("Time Zone", value: setup.timeZone)
        }
    }
}

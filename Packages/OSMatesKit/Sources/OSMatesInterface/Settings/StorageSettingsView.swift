import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Where machines' data goes: their bundles in Time Machine and the images new machines start from (ADR-0217).
public struct StorageSettingsView: View {
    public init() {}

    public var body: some View {
        Form {
            BackupsSection()
            ImageCacheSection()
        }
        .formStyle(.grouped)
    }
}

// osmatesd's setting for every machine bundle, which the command line changes too (ADR-0124).
private struct BackupsSection: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Section {
            Toggle(
                isOn: Binding(
                    get: { library.backsUpMachines }, set: { on in Task { await library.setBacksUpMachines(on) } })
            ) {
                Text(SettingsItem.backUpMachines.title)
                Text(
                    "Off: machine bundles stay out of Time Machine. Their disks are large and change while machines run. Snapshots stay on this Mac and do not replace a backup. On includes every machine.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .disabled(library.status == nil)
            .accessibilityIdentifier("settings.backUpMachines")
            .settingsItem(.backUpMachines)
            SettingProblem(library.backupsFailure)
                .accessibilityIdentifier("settings.backupsFailure")
        } header: {
            Text("Backups", bundle: .module)
        }
        .task { await library.refreshStatus() }
    }
}

// Where the images new machines start from are kept, which osmatesd moves as a job (ADR-0068). The folder panel is
// SwiftUI's file importer, set to folders.
private struct ImageCacheSection: View {
    @Environment(LibraryModel.self) private var library
    @State private var choosesFolder = false

    var body: some View {
        Section {
            if let cache = library.imageCache {
                ValueRow(SettingsWords.folder(cache.folder), identifier: "settings.imageCache.folder") {
                    Text("Location", bundle: .module)
                }
                if let absence = cache.absence {
                    warning(SettingsWords.absence(absence, of: cache))
                        .accessibilityIdentifier("settings.imageCache.absence")
                }
                if let move = library.imageCacheMove {
                    ProgressView(value: move.fraction) {
                        Text("Moving images", bundle: .module)
                    } currentValueLabel: {
                        Text(verbatim: move.message)
                    }
                    .accessibilityIdentifier("settings.imageCache.progress")
                } else if let folder = cache.unfinishedMove {
                    warning(
                        String(
                            localized: "A move to “\(SettingsWords.folder(folder))” didn’t finish.", bundle: .module)
                    )
                    .accessibilityIdentifier("settings.imageCache.unfinished")
                } else if let left = cache.leftInDefault {
                    Text(
                        "\(left.formatted(.byteCount(style: .file))) downloaded while “\(cache.volume)” was away is on your startup disk.",
                        bundle: .module
                    )
                    .accessibilityIdentifier("settings.imageCache.left")
                }
                buttons(cache)
            }
            SettingProblem(library.imageCacheFailure)
                .accessibilityIdentifier("settings.imageCacheFailure")
        } header: {
            Text(SettingsItem.downloadedImages.title)
        } footer: {
            Text(
                "New machines start from these restore images, disk images and installers. Each one is downloaded once.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
        .settingsItem(.downloadedImages)
        .task { await library.refreshStatus() }
    }

    private func buttons(_ cache: ImageCacheStatus) -> some View {
        ButtonRow(alignment: .trailing) {
            if library.imageCacheMove != nil {
                Button {
                    Task { await library.cancelImageCacheMove() }
                } label: {
                    Text("Cancel", bundle: .module)
                }
                .accessibilityIdentifier("settings.imageCache.cancel")
            } else {
                if let folder = cache.unfinishedMove {
                    Button {
                        Task { await library.moveImageCache(to: URL(filePath: folder, directoryHint: .isDirectory)) }
                    } label: {
                        Text("Finish Moving", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.imageCache.finish")
                } else if cache.leftInDefault != nil, cache.absence == nil {
                    Button {
                        Task {
                            await library.moveImageCache(to: URL(filePath: cache.folder, directoryHint: .isDirectory))
                        }
                    } label: {
                        Text("Move Them to “\(cache.volume)”", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.imageCache.gather")
                }
                if !cache.isDefault {
                    Button {
                        Task { await library.moveImageCache(to: nil) }
                    } label: {
                        Text("Use Default Folder", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.imageCache.default")
                }
                Button {
                    choosesFolder = true
                } label: {
                    Text("Change…", bundle: .module)
                }
                .accessibilityIdentifier("settings.imageCache.change")
            }
        }
        .disabled(library.status == nil)
        .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            Task { await library.moveImageCache(to: folder) }
        }
        .fileDialogMessage(Text("Choose an empty folder for downloaded images.", bundle: .module))
        .fileDialogConfirmationLabel(Text("Move Here", bundle: .module))
    }

    private func warning(_ text: String) -> some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
    }
}

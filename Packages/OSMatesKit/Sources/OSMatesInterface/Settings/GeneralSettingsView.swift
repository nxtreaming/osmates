import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// What the app does on this Mac: the menu bar extra, a machine's Quit, backups, notifications macOS turned off, and the
// background service that runs the machines, whose problems are the welcome's and the library's words (ADR-0106). The
// app gives its service buttons, which the welcome and the library share.
public struct GeneralSettingsView<ServiceActions: View>: View {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library
    @State private var showsDetails: Bool
    @State private var asksToUnregister = false
    let notificationsAreOff: Bool
    let serviceActions: () -> ServiceActions

    public init(
        notificationsAreOff: Bool, showsDetails: Bool = false,
        @ViewBuilder serviceActions: @escaping () -> ServiceActions
    ) {
        self.notificationsAreOff = notificationsAreOff
        _showsDetails = State(initialValue: showsDetails)
        self.serviceActions = serviceActions
    }

    public var body: some View {
        Form {
            MenuBarSection()
            QuitSection()
            BackupsSection()
            ImageCacheSection()
            if notificationsAreOff {
                Section {
                    Label {
                        Text(
                            "Notifications are off for OSMates. Turn them on in System Settings > Notifications.",
                            bundle: .module)
                    } icon: {
                        Image(systemName: "bell.slash")
                    }
                    .accessibilityIdentifier("settings.notificationsOff")
                } header: {
                    Text("Notifications", bundle: .module)
                }
            }
            service
        }
        .formStyle(.grouped)
        .onAppear { registration.refresh() }
    }

    private var service: some View {
        Section {
            ValueRow(SettingsWords.service(registration.status)) { Text("Status", bundle: .module) }
            if let status = library.status, registration.isEnabled {
                ValueRow(status.version, identifier: "settings.service.version") {
                    Text("Version", bundle: .module)
                }
            }
            if let problem = registration.problem {
                ExplanationView(problem.explanation)
                    .accessibilityIdentifier("settings.service.problem")
            } else if let failure = registration.unregisterFailure {
                Label {
                    Text("macOS didn’t unregister it: \(failure)", bundle: .module)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("settings.service.unregisterFailure")
            }
            HStack {
                Spacer()
                if registration.isEnabled {
                    Button {
                        asksToUnregister = true
                    } label: {
                        Text("Unregister…", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.service.unregister")
                } else {
                    serviceActions()
                }
            }
            if let status = library.status, registration.isEnabled {
                DisclosureGroup(isExpanded: $showsDetails) {
                    ValueRow(String(status.processIdentifier), identifier: "settings.service.process") {
                        Text("Process ID", bundle: .module)
                    }
                    ValueRow(SettingsWords.networks(status.runningNetworks), identifier: "settings.service.networks") {
                        Text("Running Networks", bundle: .module)
                    }
                } label: {
                    Text("Details", bundle: .module)
                }
                .accessibilityIdentifier("settings.service.details")
            }
        } header: {
            Text("Background Service", bundle: .module)
        } footer: {
            Text("It runs your machines, also after you quit OSMates.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .confirmationDialog(
            Text("Unregister the background service?", bundle: .module), isPresented: $asksToUnregister,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await registration.unregister() }
            } label: {
                Text("Unregister", bundle: .module)
            }
        } message: {
            Text(
                "No machine can start until you register it again here. OSMates doesn’t register it by itself.",
                bundle: .module)
        }
    }
}

// The menu bar extra, off until the person turns it on here (ADR-0111).
private struct MenuBarSection: View {
    @AppStorage(MenuBarPreference.key) private var showsMenuBarExtra = false

    var body: some View {
        Section {
            Toggle(isOn: $showsMenuBarExtra) {
                Text("Show OSMates in the menu bar", bundle: .module)
                Text(
                    "Lists the machines that run, with quick actions. While it shows, closing the library keeps OSMates open.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("settings.menuBarExtra")
        } header: {
            Text("Menu Bar", bundle: .module)
        }
    }
}

// What a machine's Quit does; each worker reads it from the app's defaults at the quit (ADR-0091).
private struct QuitSection: View {
    @AppStorage(QuitPreference.key) private var quitChoice = QuitChoice.ask

    var body: some View {
        Section {
            Picker(selection: $quitChoice) {
                ForEach(QuitChoice.allCases, id: \.self) { choice in
                    Text(SettingsWords.quit(choice)).tag(choice)
                }
            } label: {
                Text("When you quit a machine", bundle: .module)
            }
            .accessibilityIdentifier("settings.quitChoice")
        } header: {
            Text("Machines", bundle: .module)
        } footer: {
            Text(
                "Quitting OSMates from its library stops no machine. Quitting a machine, with ⌘Q in its window or from its Dock icon, does what you choose here. Logging out or restarting the Mac never asks: it suspends machines that can be suspended, unless you choose Shut Down.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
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
                Text("Back up machines with Time Machine", bundle: .module)
                Text(
                    "Off: machine bundles stay out of Time Machine. Their disks are large and change while machines run. Snapshots stay on this Mac and do not replace a backup. On includes every machine.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
            .disabled(library.status == nil)
            .accessibilityIdentifier("settings.backUpMachines")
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
            Text("Downloaded Images", bundle: .module)
        } footer: {
            Text(
                "New machines start from these restore images, disk images and installers. Each one is downloaded once.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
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

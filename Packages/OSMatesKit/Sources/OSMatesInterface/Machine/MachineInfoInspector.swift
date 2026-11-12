import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The facts of a machine that rarely change, each value selectable, with Machine Settings… where they change
// (ADR-0155 point 8). Nothing the person needs to stay in control is only here.
public struct MachineInfoInspector: View {
    @Environment(\.libraryHandlers) private var handlers
    private let facts: MachineOverviewFacts

    public init(_ facts: MachineOverviewFacts) {
        self.facts = facts
    }

    public var body: some View {
        let entry = facts.entry
        Form {
            Section {
                ValueRow(entry.systemTitle ?? LibraryWords.system(entry.system), identifier: "info.system") {
                    Text("System", bundle: .module)
                }
                if let build = entry.build {
                    ValueRow(build) { Text("Build", bundle: .module) }
                }
                if let setup = entry.configuration?.source?.windows {
                    WindowsEditionRows(setup: setup)
                }
            }
            Section(String(localized: "Hardware", bundle: .module)) {
                if let configuration = entry.configuration {
                    ValueRow(configuration.cpuCount.formatted()) { Text("CPUs", bundle: .module) }
                    ValueRow(Formats.size(configuration.memorySize)) { Text("Memory", bundle: .module) }
                    ValueRow(OverviewWords.disk(size: configuration.diskSize, allocated: facts.info?.disk?.allocated)) {
                        Text("Disk", bundle: .module)
                    }
                }
                ValueRow(CreatorWords.display(entry.display)) { Text("Display", bundle: .module) }
                if let configuration = entry.configuration {
                    ValueRow(LibraryWords.engine(configuration.engine), identifier: "info.engine") {
                        Text("Engine", bundle: .module)
                        if let note = configuration.chosenEngineFacts.flatMap(LibraryWords.engineNote) {
                            Text(verbatim: note)
                        }
                    }
                }
            }
            if let disks = facts.info?.dataDisks, !disks.isEmpty {
                // The disks an import brought beside the machine's own (ADR-0147 point 7).
                Section(String(localized: "Other Disks", bundle: .module)) {
                    ForEach(disks, id: \.number) { disk in
                        LabeledContent {
                            Text(verbatim: OverviewWords.disk(size: disk.size, allocated: disk.allocated))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        } label: {
                            Text("Disk \(disk.number)", bundle: .module)
                            Text("From \(ImportProblem.shown(disk.from))", bundle: .module)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                .accessibilityIdentifier("info.otherDisks")
            }
            LocaleSection(
                configuration: entry.configuration,
                guest: entry.state == .running ? facts.info?.agent : nil, layoutNames: facts.keyboardLayoutNames)
            if let configuration = entry.configuration {
                Section(String(localized: "Account", bundle: .module)) {
                    ValueRow(configuration.account.user) { Text("User", bundle: .module) }
                }
            }
            origin
            if entry.actions.allows(.openSettings) {
                Section {
                    MachineActionButton(item: facts.actions.item(.openSettings), entry: entry)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var origin: some View {
        let entry = facts.entry
        Section(String(localized: "Origin", bundle: .module)) {
            if let configuration = entry.configuration {
                ValueRow(Formats.precise(configuration.createdAt)) { Text("Created", bundle: .module) }
                if let origin = configuration.origin {
                    if origin.templateSince != nil {
                        ValueRow(OverviewWords.clonedFrom(origin)) { Text("Made from Template", bundle: .module) }
                    } else {
                        ValueRow(OverviewWords.clonedFrom(origin)) { Text("Cloned From", bundle: .module) }
                    }
                    if let copy = MacICloud.copyNote(configuration, forAgent: false) {
                        Text(verbatim: copy)
                            .accessibilityIdentifier("library.keptIdentifier")
                    }
                }
                if let since = configuration.templateSince {
                    ValueRow(Formats.precise(since)) { Text("Template Since", bundle: .module) }
                }
                if let imported = configuration.imported {
                    Text(verbatim: imported.line)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("library.imported")
                    if let warning = imported.identityWarning {
                        Text(verbatim: warning)
                    }
                    let behind = imported.leftBehindLines
                    if !behind.isEmpty {
                        LabeledContent {
                        } label: {
                            Text("Stays Behind", bundle: .module)
                            ForEach(behind, id: \.self) { line in
                                Text(verbatim: line)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("library.staysBehind")
                    }
                }
            }
            if let words = OverviewWords.origin(entry) {
                LabeledContent {
                } label: {
                    Text(verbatim: OverviewWords.lifetime(entry))
                    Text(verbatim: words)
                        .foregroundStyle(.primary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("info.lifetime")
            }
        }
    }
}

// The edition Windows installs, as osmatesd resolved it when the creation began (ADR-0115).
struct WindowsEditionRows: View {
    let setup: WindowsSetup

    var body: some View {
        if setup.isUpgrade {
            LabeledContent {
                Text(verbatim: setup.editionName)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            } label: {
                Text("Edition", bundle: .module)
                Text(
                    "Windows 11 Pro installs, and its first sign-in upgrades it with Microsoft’s setup key.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
        } else {
            ValueRow(setup.editionName) { Text("Edition", bundle: .module) }
        }
    }
}

// What the guest reads now while it runs, through the documented readers (ADR-0125), else what its set-up set: macOS's
// with what the guest did not take, Windows' as osmatesd resolved it (ADR-0115). Layouts by this Mac's names.
struct LocaleSection: View {
    let configuration: MachineDetails?
    var macOS: MacOSLocale?
    var windows: WindowsSetup?
    let guest: GuestAgentStatus?
    let layoutNames: [String: String]

    init(
        configuration: MachineDetails?, macOS: MacOSLocale? = nil, windows: WindowsSetup? = nil,
        guest: GuestAgentStatus?, layoutNames: [String: String]
    ) {
        self.configuration = configuration
        self.macOS = macOS ?? configuration?.source?.macOSLocale
        self.windows = windows ?? configuration?.source?.windows
        self.guest = guest
        self.layoutNames = layoutNames
    }

    var body: some View {
        if configuration?.operatingSystem == .linux {
            linux
        } else if let locale = guest?.locale {
            Section(String(localized: "Language & Region", bundle: .module)) {
                if let languages = locale.languages, !languages.isEmpty {
                    ValueRow(languages.map(CreatorWords.language).formatted(.list(type: .and))) {
                        Text("Languages", bundle: .module)
                    }
                }
                if let region = locale.locale {
                    ValueRow(CreatorWords.region(region)) { Text("Region", bundle: .module) }
                }
                if let layout = locale.layout {
                    LabeledContent {
                        Text(verbatim: layoutNames[layout] ?? GuestText.escaped(layout))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    } label: {
                        Text("Keyboard", bundle: .module)
                        if let kind = locale.inputSourceKind, kind != .layout {
                            Text(
                                "OSMates pastes text while the machine types through an input method.", bundle: .module
                            )
                            .foregroundStyle(.primary)
                        } else if guest?.layoutOnThisMac == false {
                            Text("This Mac lacks the layout, so OSMates pastes text there.", bundle: .module)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                ValueRow(locale.timeZone) { Text("Time Zone", bundle: .module) }
            }
        } else if let macOS {
            Section(String(localized: "Language & Region", bundle: .module)) {
                ValueRow(macOS.languages.map(CreatorWords.language).formatted(.list(type: .and))) {
                    Text("Languages", bundle: .module)
                }
                ValueRow(CreatorWords.region(macOS.locale)) { Text("Region", bundle: .module) }
                ValueRow(macOS.keyboardLayouts.map { layoutNames[$0] ?? $0 }.formatted(.list(type: .and))) {
                    Text("Keyboards", bundle: .module)
                }
                ValueRow(macOS.timeZone) { Text("Time Zone", bundle: .module) }
                if let notSet = macOS.notSet, !notSet.isEmpty {
                    Text(verbatim: OverviewWords.notSet(notSet, names: layoutNames))
                }
            }
        } else if let windows {
            Section(String(localized: "Language & Region", bundle: .module)) {
                ValueRow(CreatorWords.language(windows.language)) { Text("Language", bundle: .module) }
                ValueRow(CreatorWords.region(windows.region)) { Text("Region", bundle: .module) }
                ValueRow(
                    CreatorWords.keyboards(
                        windows.keyboards.compactMap {
                            WindowsKeyboards.keyboard(WindowsKeyboards.keyboardIdentifier(of: $0))
                        })
                ) { Text("Keyboards", bundle: .module) }
                ValueRow(windows.timeZone) { Text("Time Zone", bundle: .module) }
            }
        }
    }

    // What systemd's localed and timedated give while it runs, else what its cloud-init was given (ADR-0165).
    @ViewBuilder private var linux: some View {
        let given = configuration?.source?.linuxLocale
        if let locale = guest?.locale {
            Section(String(localized: "Language & Region", bundle: .module)) {
                if let language = locale.locale {
                    ValueRow(GuestText.escaped(language)) { Text("Locale", bundle: .module) }
                }
                if let layout = locale.layout {
                    LabeledContent {
                        Text(verbatim: Self.linuxLayouts(GuestText.escaped(layout)))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    } label: {
                        Text("Keyboard", bundle: .module)
                        if layout != LinuxKeyboards.us {
                            Text("OSMates types only on the US layout, so it pastes text there.", bundle: .module)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                ValueRow(GuestText.escaped(locale.timeZone)) { Text("Time Zone", bundle: .module) }
            }
        } else if let given {
            Section(String(localized: "Language & Region", bundle: .module)) {
                ValueRow(given.locale ?? String(localized: "The image's", bundle: .module)) {
                    Text("Locale", bundle: .module)
                }
                ValueRow(Self.linuxLayouts(given.keyboardLayouts)) { Text("Keyboards", bundle: .module) }
                ValueRow(given.timeZone) { Text("Time Zone", bundle: .module) }
            }
        }
    }

    // The layouts OSMates maps to by their names, others as they are.
    static func linuxLayouts(_ layouts: String) -> String {
        layouts.split(separator: ",").map { LinuxKeyboards.name(of: String($0)) ?? String($0) }
            .formatted(.list(type: .and))
    }
}

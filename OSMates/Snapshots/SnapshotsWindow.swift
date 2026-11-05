import AppKit
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesPresentation
import QuickLook
import SwiftUI

// One window per machine with its snapshots, opened from the Machine menus and by link; it opens only with a machine
// (ADR-0079).
struct SnapshotsWindow: View {
    static let id = "machine-snapshots"

    let machine: VirtualMachineID
    @Environment(\.daemon) private var daemon
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var model: SnapshotsModel?

    var body: some View {
        Group {
            if let model, model.isLoaded {
                SnapshotBrowser(model: model)
            } else if let problem = model?.connectionProblem {
                DaemonUnavailableView(problem: problem)
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 520, minHeight: 360)
        // Otherwise SwiftUI hands its link to the library window, which comes forward instead.
        .handlesExternalEvents(preferring: [link], allowing: [link])
        .onOpenURL { url in
            if AppLink(url) == AppLink(machine: machine, destination: .snapshots) {
                openWindow(id: Self.id, value: machine)
            }
        }
        .task(id: machine) {
            guard let daemon else { return }
            let model = SnapshotsModel(machine: machine, service: daemon.service, jobs: daemon.jobs)
            self.model = model
            await model.run()
            if model.isGone {
                // Also over a sheet or an alert: nothing of a deleted machine is left to save.
                withTransaction(\.dismissBehavior, .destructive) {
                    dismissWindow(id: Self.id, value: machine)
                }
            }
        }
    }

    private var link: String {
        AppLink(machine: machine, destination: .snapshots).url.absoluteString
    }
}

struct SnapshotBrowser: View {
    @Bindable var model: SnapshotsModel
    @Environment(WindowRequests.self) private var requests
    @State private var showsTakeSheet = false
    @State private var renaming: UUID?
    @State private var previewURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            if let mark = model.undoTarget?.session {
                AgentSessionBanner(mark: mark, machine: model.name) {
                    Task { await confirmUndo() }
                }
                Divider()
            }
            list
        }
        .navigationTitle(model.name)
        .navigationSubtitle(Text("Snapshots"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showsTakeSheet = true
                } label: {
                    Label("Take Snapshot…", systemImage: "camera")
                }
                .disabled(!canTake)
                .help("Take a snapshot of the machine")
                .accessibilityIdentifier("snapshots.take")
                Button {
                    if let snapshot = selected { Task { await confirmRevert(snapshot.record) } }
                } label: {
                    Label("Revert…", systemImage: "clock.arrow.circlepath")
                }
                .disabled(selected == nil || model.pending != nil)
                .help("Return the machine to the selected snapshot")
                .accessibilityIdentifier("snapshots.revert")
            }
        }
        .sheet(isPresented: $showsTakeSheet) {
            TakeSnapshotSheet(model: model)
        }
        .alert(
            model.failure.map { SnapshotText.failureTitle($0.action, machine: model.name) } ?? "",
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            presenting: model.failure
        ) { _ in
            Button("OK") {}
        } message: { failure in
            Text(Explanation(failure.error).description)
        }
        .onChange(of: model.isLoaded, initial: true) { takeRequests() }
        .onChange(of: requests.snapshotSheets) { takeRequests() }
    }

    private var list: some View {
        List(selection: $model.selection) {
            if let pending = model.pending {
                PendingSnapshotRow(pending: pending)
            }
            ForEach(model.snapshots) { details in
                SnapshotRow(details: details, model: model, renaming: $renaming)
                    .tag(details.id)
            }
        }
        .accessibilityLabel("Snapshots")
        .overlay {
            if model.isLoaded, model.snapshots.isEmpty, model.pending == nil {
                ContentUnavailableView(
                    "No Snapshots", systemImage: "camera",
                    description: Text("Take a snapshot to return the machine to this moment later."))
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let id = ids.first, let details = model.details(of: id) {
                actions(for: details)
            }
        } primaryAction: { ids in
            if let id = ids.first { renaming = id }
        }
        .onDeleteCommand {
            if let snapshot = selected { Task { await confirmDelete(snapshot) } }
        }
        .onKeyPress(.space) {
            guard let snapshot = selected else { return .ignored }
            Task { await preview(snapshot) }
            return .handled
        }
        .onKeyPress(.return) {
            guard renaming == nil, let snapshot = selected else { return .ignored }
            renaming = snapshot.id
            return .handled
        }
        .quickLookPreview($previewURL)
        .accessibilityIdentifier("snapshots.list")
    }

    @ViewBuilder private func actions(for details: SnapshotDetails) -> some View {
        Button("Revert…") { Task { await confirmRevert(details.record) } }
            .disabled(model.pending != nil)
        Button("Rename") { renaming = details.id }
        Button(details.record.isKept ? "Don’t Keep" : "Keep") {
            Task { await model.setKept(details.record, !details.record.isKept) }
        }
        Button("Quick Look") { Task { await preview(details) } }
            .disabled(!details.hasScreen)
        Divider()
        Button("Delete…") { Task { await confirmDelete(details) } }
    }

    private var selected: SnapshotDetails? {
        guard model.selection.count == 1, let id = model.selection.first else { return nil }
        return model.details(of: id)
    }

    private var canTake: Bool {
        model.isLoaded && model.pending == nil && model.state != .starting && model.state != .stopping
    }

    // The app's Machine menu asked for the sheet before the window showed.
    private func takeRequests() {
        guard model.isLoaded else { return }
        if requests.takeSnapshotSheet(of: model.machine) {
            showsTakeSheet = true
        }
    }

    private func confirmRevert(_ snapshot: SnapshotRecord) async {
        guard let plan = model.revertPlan(for: snapshot) else { return }
        guard
            await Confirmation.ask(
                SnapshotText.revertTitle(plan), detail: SnapshotText.revertMessage(plan),
                action: String(localized: "Revert"), style: plan.revertIsDefault ? .ordinary : .withoutDefault,
                on: NSApp.keyWindow)
        else { return }
        await model.revert(to: snapshot)
    }

    // Without a default button, as everywhere Undo Agent Session asks (ADR-0077 point 10).
    private func confirmUndo() async {
        guard let target = model.undoTarget, let plan = model.revertPlan(for: target, undoing: true) else { return }
        guard
            await Confirmation.ask(
                SnapshotText.revertTitle(plan), detail: SnapshotText.revertMessage(plan),
                action: String(localized: "Undo Session"), style: .withoutDefault, on: NSApp.keyWindow)
        else { return }
        await model.undoAgentSession()
    }

    private func confirmDelete(_ details: SnapshotDetails) async {
        guard
            await Confirmation.ask(
                SnapshotText.deleteTitle(details.record), detail: SnapshotText.deleteMessage(details),
                action: String(localized: "Delete"), style: .withoutDefault, on: NSApp.keyWindow)
        else { return }
        await model.delete(details.record)
    }

    // Quick Look shows the full screen from a file, named as the snapshot.
    private func preview(_ details: SnapshotDetails) async {
        guard let png = await model.screen(of: details.id) else { return }
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "Snapshot Screens/\(details.id)", directoryHint: .isDirectory)
        let name = details.record.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let file = folder.appending(path: "\(name).png")
        do {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try png.write(to: file)
            previewURL = file
        } catch {
            model.failure = SnapshotsModel.Failure(action: .preview, error: error)
        }
    }
}

// A snapshot: its screen, name, date, contents, why it was taken, and what deleting it frees.
struct SnapshotRow: View {
    let details: SnapshotDetails
    let model: SnapshotsModel
    @Binding var renaming: UUID?
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SnapshotThumbnail(snapshot: details.id, hasScreen: details.hasScreen, model: model)
                .frame(width: 120)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if renaming == details.id {
                    TextField("Name", text: $name)
                        .focused($nameFocused)
                        .onSubmit { commit() }
                        .onExitCommand { renaming = nil }
                        .onAppear {
                            name = snapshot.name
                            nameFocused = true
                        }
                        .onChange(of: nameFocused) { _, focused in
                            if !focused { commit() }
                        }
                        .accessibilityIdentifier("snapshots.rename")
                } else {
                    Text(snapshot.name)
                        .font(.headline)
                }
                Text(snapshot.createdAt, format: .relative(presentation: .named))
                    .foregroundStyle(.secondary)
                Text(SnapshotText.contents(details))
                    .foregroundStyle(.secondary)
                if let caveat = snapshot.caveat {
                    Text(caveat)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let origin = SnapshotText.origin(snapshot) {
                    Text(origin)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    if snapshot.isKept {
                        Label("Kept", systemImage: "pin.fill")
                            .font(.caption)
                    }
                    if let files = SnapshotText.files(details) {
                        Text(files)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .help(SnapshotText.filesHelp)
                    }
                    if let frees = SnapshotText.frees(details) {
                        Text(frees)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: renaming == details.id ? .contain : .ignore)
        .accessibilityLabel(Text(SnapshotText.accessibilityLabel(details)))
    }

    private var snapshot: SnapshotRecord {
        details.record
    }

    private func commit() {
        guard renaming == details.id else { return }
        renaming = nil
        let name = name
        Task { await model.rename(snapshot, to: name) }
    }
}

struct PendingSnapshotRow: View {
    let pending: SnapshotsModel.PendingSnapshot

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(.quaternary)
                .aspectRatio(16 / 10, contentMode: .fit)
                .frame(width: 120)
                .overlay { ProgressView().controlSize(.small) }
            VStack(alignment: .leading) {
                Text(pending.name ?? String(localized: "New snapshot"))
                    .font(.headline)
                Text(pending.includesMemory ? "Saving memory and disk…" : "Saving the disk…")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

// The screen at 240 pixels, decoded once per snapshot.
struct SnapshotThumbnail: View {
    let snapshot: UUID
    let hasScreen: Bool
    let model: SnapshotsModel
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(.quaternary)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: "camera")
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .task(id: snapshot) {
            guard hasScreen else { return }
            if let cached = SnapshotImages.shared.image(of: snapshot) {
                image = cached
                return
            }
            guard let png = await model.screen(of: snapshot) else { return }
            image = SnapshotImages.shared.decode(png, of: snapshot)
        }
    }
}

@MainActor
final class SnapshotImages {
    static let shared = SnapshotImages()
    static let maximumPixelSize = 240

    private let cache = NSCache<NSUUID, CGImage>()

    func image(of snapshot: UUID) -> CGImage? {
        cache.object(forKey: snapshot as NSUUID)
    }

    // A PNG has no thumbnail of its own, so ImageIO makes one from the full image.
    func decode(_ png: Data, of snapshot: UUID) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixelSize,
                    kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: snapshot as NSUUID)
        return image
    }
}

// An agent changed the machine; the person can take back everything since in one step.
struct AgentSessionBanner: View {
    let mark: AgentSessionMark
    let machine: String
    let undo: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "sparkles")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(SnapshotText.banner(mark, machine: machine))
            Spacer()
            Button("Undo Session…", action: undo)
                .accessibilityIdentifier("snapshots.undoSession")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
    }
}

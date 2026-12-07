import OSMatesDomain
import OSMatesPresentation
import QuickLook
import SwiftUI

// The app's part: an alert before what cannot be taken back, and Machine Settings' Snapshots pane.
public struct SnapshotsHost {
    public var ask: @MainActor (SnapshotQuestion) async -> Bool
    public var showAutomaticSnapshots: @MainActor () -> Void

    public init(
        ask: @escaping @MainActor (SnapshotQuestion) async -> Bool = { _ in false },
        showAutomaticSnapshots: @escaping @MainActor () -> Void = {}
    ) {
        self.ask = ask
        self.showAutomaticSnapshots = showAutomaticSnapshots
    }
}

public struct SnapshotQuestion: Hashable, Sendable {
    public enum Button: Hashable, Sendable {
        // Return takes it: the machine is saved first.
        case byDefault
        case withoutDefault
        case destructive
    }

    public var words: ConfirmationWords
    public var button: Button
}

// A machine's snapshots in the library: the table, the inspector, the sheets and Quick Look (ADR-0155 point 10).
public struct SnapshotsView: View {
    @Bindable private var model: SnapshotsModel
    @Binding private var showsTakeSheet: Bool
    @Binding private var isInspectorShown: Bool
    private let host: SnapshotsHost
    @State private var renaming: SnapshotRecord?
    @State private var previewURL: URL?
    @State private var previewing: Task<Void, Never>?

    public init(
        model: SnapshotsModel, showsTakeSheet: Binding<Bool>, isInspectorShown: Binding<Bool>, host: SnapshotsHost
    ) {
        self.model = model
        _showsTakeSheet = showsTakeSheet
        _isInspectorShown = isInspectorShown
        self.host = host
    }

    public var body: some View {
        SnapshotsTable(
            model: model, generation: model.generation, selection: model.selection, sort: model.sort,
            canRevert: model.canRevert,
            actions: SnapshotsTable.Actions(
                revert: revert, rename: { renaming = $0.record },
                keep: { details, kept in
                    Task { await model.setKept(details.record, kept) }
                }, preview: preview, delete: delete)
        )
        .overlay {
            if model.rows.isEmpty, model.pending == nil {
                // A click beside the button reaches the table, which then has the focus Delete and ⌘⌫ follow.
                ContentUnavailableView {
                    Label(String(localized: "No Snapshots", bundle: .module), systemImage: "camera")
                        .allowsHitTesting(false)
                } description: {
                    Text("Take a snapshot to save this machine as it is now.", bundle: .module)
                        .allowsHitTesting(false)
                } actions: {
                    Button(MachineAction.takeSnapshot.title) { showsTakeSheet = true }
                        .disabled(!model.canTakeSnapshot)
                        .accessibilityIdentifier("snapshots.emptyTake")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Spacer()
                    Button(String(localized: "Automatic Snapshots…", bundle: .module)) {
                        host.showAutomaticSnapshots()
                    }
                    .buttonStyle(.link)
                    .help(String(localized: "Choose when OSMates takes snapshots by itself", bundle: .module))
                    .accessibilityIdentifier("snapshots.automatic")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .inspector(isPresented: $isInspectorShown) {
            SnapshotInspector(model: model)
                .inspectorColumnWidth(min: 220, ideal: 280, max: 420)
        }
        .toolbar { toolbar }
        .sheet(isPresented: $showsTakeSheet) {
            TakeSnapshotSheet(model: model)
        }
        .sheet(item: $renaming) { record in
            RenameSnapshotSheet(model: model, snapshot: record)
        }
        .alert(
            model.failure.map { SnapshotWords.failureTitle($0.action, machine: model.name) } ?? "",
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            presenting: model.failure
        ) { failure in
            Button(String(localized: "OK", bundle: .module), role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            ForEach(model.actions(of: failure), id: \.self) { action in
                Button(action.title()) { Task { await model.perform(action) } }
            }
        } message: { failure in
            Text(verbatim: Explanation(failure.error).description)
        }
        .quickLookPreview($previewURL)
        // Quick Look closed its panel: its copy goes.
        .onChange(of: previewURL) { _, url in
            if url == nil {
                model.closeQuickLook()
            }
        }
        .onDisappear(perform: closePreview)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                showsTakeSheet = true
            } label: {
                Label(MachineAction.takeSnapshot.title, systemImage: "camera")
            }
            .disabled(!model.canTakeSnapshot)
            .help(MachineAction.takeSnapshot.help)
            .accessibilityIdentifier("snapshots.take")
            Button {
                if let details = model.selected { revert(details) }
            } label: {
                Label(String(localized: "Revert…", bundle: .module), systemImage: "clock.arrow.circlepath")
            }
            .disabled(model.selected == nil || !model.canRevert)
            .help(String(localized: "Return the machine to the selected snapshot", bundle: .module))
            .accessibilityIdentifier("snapshots.revert")
            Button {
                isInspectorShown.toggle()
            } label: {
                Label(String(localized: "Inspector", bundle: .module), systemImage: "info.circle")
            }
            .help(
                isInspectorShown
                    ? String(localized: "Hide the inspector", bundle: .module)
                    : String(localized: "Show the inspector", bundle: .module)
            )
            .accessibilityIdentifier("snapshots.inspector")
        }
    }

    private func revert(_ details: SnapshotDetails) {
        guard model.canRevert, let plan = model.revertPlan(for: details.record) else { return }
        Task {
            let question = SnapshotQuestion(
                words: SnapshotWords.revert(plan), button: plan.revertIsDefault ? .byDefault : .withoutDefault)
            guard await host.ask(question) else { return }
            await model.revert(to: details.record)
        }
    }

    private func delete(_ details: SnapshotDetails) {
        Task {
            guard await host.ask(SnapshotQuestion(words: SnapshotWords.delete(details), button: .destructive)) else {
                return
            }
            await model.delete(details.record)
        }
    }

    // Space again, or the panel's close, closes it, also while its copy is being made.
    private func preview(_ details: SnapshotDetails) {
        guard details.hasScreen else { return }
        if previewURL != nil || previewing != nil {
            closePreview()
            return
        }
        previewing = Task {
            let url = await model.quickLookCopy(of: details.id)
            guard !Task.isCancelled else { return }
            previewing = nil
            previewURL = url
        }
    }

    private func closePreview() {
        previewing?.cancel()
        previewing = nil
        previewURL = nil
        model.closeQuickLook()
    }
}

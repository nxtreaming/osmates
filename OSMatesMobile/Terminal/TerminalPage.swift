import OSMatesMobileDomain
import OSMatesMobilePresentation
import SwiftUI

struct TerminalPage: View {
    let reference: MachineReference
    @Environment(AppModel.self) private var app
    @Environment(TerminalShelf.self) private var shelf

    var body: some View {
        Group {
            if let session = shelf.session(of: reference) { TerminalContent(session: session) } else { Color.clear }
        }
        .onAppear { shelf.open(reference, in: app.library) }
    }
}

private struct TerminalContent: View {
    let session: TerminalSession
    @Environment(AppModel.self) private var app
    @Environment(TerminalShelf.self) private var shelf
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var model: TerminalModel { session.model }
    private var machine: String { model.summary?.name ?? "" }
    private var mac: PairedMac? { app.library.mac(model.reference.macID)?.mac }

    var body: some View {
        @Bindable var session = session
        TerminalCanvas(view: session.view, isHidden: !model.didOpen)
            .padding(.horizontal, 4)
            .opacity(model.didOpen ? 1 : 0)
            .background { Color(.systemBackground).ignoresSafeArea() }
            .overlay { cover }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.didOpen, case .over(let ending) = model.phase {
                    EndedBar(words: words(ending), canRetry: ending.canRetry, again: again)
                } else if session.isTyping {
                    TerminalKeyRow(session: session)
                }
            }
            .navigationTitle(Text(verbatim: machine))
            .navigationSubtitle(Text(verbatim: model.title ?? ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.phase == .open {
                    ToolbarItem {
                        Button("Keyboard", systemImage: "keyboard") {
                            _ =
                                session.isTyping
                                ? session.view.resignFirstResponder() : session.view.becomeFirstResponder()
                        }
                    }
                }
                ToolbarItem {
                    Button("Close Terminal", systemImage: "xmark") {
                        shelf.close(model.reference)
                        dismiss()
                    }
                }
            }
            // The system's keyboard is see-through, and the tabs would show behind it.
            .toolbarVisibility(session.isTyping ? .hidden : .automatic, for: .tabBar)
            .focusedSceneValue(\.machine, model.reference)
            .onChange(of: model.phase, initial: true) { phaseChanged() }
            .onChange(of: app.library.isCurrent(model.reference.macID)) { model.didWake() }
            .confirmationDialog(
                "Open This Link?", isPresented: $session.link.isPresent(), titleVisibility: .visible,
                presenting: session.link
            ) { url in
                Button("Open Link") { openURL(url) }
            } message: { url in
                Text(verbatim: url.absoluteString)
            }
            .alert(
                "The New Keys Weren’t Accepted", isPresented: Bindable(model).refusal.isPresent(),
                presenting: model.refusal
            ) { _ in
            } message: { failure in
                Text(verbatim: failure.text(mac: mac))
            }
    }

    private func phaseChanged() {
        switch model.phase {
        case .open: _ = session.view.becomeFirstResponder()
        case .over:
            _ = session.view.resignFirstResponder()
            if model.didOpen { AccessibilityNotification.Announcement("The terminal has ended").post() }
        case .opening: break
        }
    }

    private func again() {
        let isCurrent = app.library.isCurrent(model.reference.macID)
        Task {
            if !isCurrent { await app.library.retry(model.reference.macID) }
            session.reopen()
        }
    }

    @ViewBuilder private var cover: some View {
        switch model.phase {
        case .opening: ProgressView("Connecting…")
        case .over(.newHostKeys(let fingerprints)) where !model.didOpen:
            NewHostKeysView(model: model, machine: machine, fingerprints: fingerprints)
        case .over(let ending) where !model.didOpen:
            ProblemView(words: words(ending)) { if ending.canRetry { Button("Try Again", action: again) } }
        case .open, .over: EmptyView()
        }
    }

    private func words(_ ending: TerminalModel.Ending) -> PageWords {
        ending.words(machine: machine, mac: mac)
    }
}

// Under what the shell printed, which stays to be read and copied.
private struct EndedBar: View {
    let words: PageWords
    let canRetry: Bool
    let again: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // At the largest sizes the words need the width.
        let layout =
            typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        layout {
            Label {
                VStack(alignment: .leading) {
                    Text(words.title).font(.headline)
                    Text(verbatim: words.detail).font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: words.symbol).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            if !typeSize.isAccessibilitySize { Spacer() }
            if canRetry { Button("New Shell", action: again).buttonStyle(.glassProminent).controlSize(.large) }
        }
        .padding()
        .background(.bar)
    }
}

private struct NewHostKeysView: View {
    let model: TerminalModel
    let machine: String
    let fingerprints: [String]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "key.viewfinder").font(.largeTitle).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("The Machine Has New SSH Keys").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(
                    "“\(machine)” shows other keys than before. That is expected after its system was installed again. Otherwise something else may answer in its place."
                )
                .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(fingerprints, id: \.self) { fingerprint in
                        Text(verbatim: fingerprint).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                }
                Button {
                    Task {
                        await model.acceptHostKeys(
                            reason: String(
                                localized: "Accept the new SSH keys of “\(machine)”",
                                comment: "Confirmed with Touch ID"))
                    }
                } label: {
                    if model.isAccepting { ProgressView() } else { Text("Accept New Keys") }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isAccepting)
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: 480)
            .containerRelativeFrame(.horizontal)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
    }
}

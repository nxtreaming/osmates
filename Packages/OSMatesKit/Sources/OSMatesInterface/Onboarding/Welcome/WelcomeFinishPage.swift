import AppKit
import OSMatesPresentation
import SwiftUI

// Page 7: the first machine's state as the hero, its progress at full width, an agent's question while it waits, and
// a prompt to try in a connected agent. Done is the one prominent button (ADR-0236 point 13, visual-design §13.7).
struct WelcomeFinishPage: View {
    let journey: WelcomeJourney
    let handlers: WelcomeHandlers
    @State private var choosesFile: FirstMachineStep.Creation?

    private var finish: WelcomeJourney.Finish { journey.finish }
    private var creations: [WelcomeCreation] { WelcomeCreation.shown(journey.machine.creations) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeroHeader(title: WelcomeWords.finishTitle(finish), lead: WelcomeWords.finishLead(finish)) {
                WelcomeFinishHero(finish: finish, first: creations.first)
            }
            if journey.finishesSetupAssistant {
                Text(verbatim: WelcomeWords.finishSetupAssistant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 16)
                    .accessibilityIdentifier("welcome.finish.setupAssistant")
            }
            if let question = journey.agents.question {
                GroupBox {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised")
                            .font(.title2)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: Self.symbolColumn)
                            .accessibilityHidden(true)
                        Text(verbatim: WelcomeWords.asking(question.question.client.displayName))
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 12)
                        Button(WelcomeWords.answer) { handlers.answer(question) }
                            .controlSize(.large)
                            .accessibilityIdentifier("welcome.finish.answer")
                    }
                    .padding(4)
                }
                .padding(.top, 28)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("welcome.finish.question")
            }
            if case .failed(_, let explanation) = finish {
                VStack(alignment: .leading, spacing: 12) {
                    WelcomeProblem(explanation)
                        .accessibilityIdentifier("welcome.finish.failure")
                    if let failure = journey.machine.failure, failure.neededFile != nil {
                        Button(WelcomeWords.chooseFileAndResume) { choosesFile = failure }
                            .controlSize(.large)
                            .accessibilityIdentifier("welcome.finish.chooseFile")
                    }
                }
                .padding(.top, 28)
            }
            if !progress.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(progress) { creation in
                        WelcomeCreationRow(creation: creation)
                    }
                }
                .padding(.top, journey.agents.question == nil && !isFailed ? 28 : 20)
                .accessibilityIdentifier("welcome.finish.progress")
            }
            if let tryIt = journey.tryIt {
                WelcomeTryIt(tryIt: tryIt)
                    .padding(.top, 28)
            }
        }
        .fileImporter(
            isPresented: Binding(get: { choosesFile != nil }, set: { if !$0 { choosesFile = nil } }),
            allowedContentTypes: choosesFile?.neededFile.map(WelcomeMachinePage.types) ?? []
        ) { result in
            guard case .success(let url) = result, let creation = choosesFile, let kind = creation.neededFile else {
                return
            }
            let opened = handlers.opened(url, [kind])
            Task { await journey.machine.resume(creation, with: opened) }
        }
    }

    // The bar hides here, and with Both the template for agents can still be setting up after the desktop.
    private var progress: [WelcomeCreation] {
        guard creations.contains(where: \.isUnderWay) else { return [] }
        return isFailed ? creations.filter(\.isUnderWay) : creations
    }

    private var isFailed: Bool {
        if case .failed = finish { true } else { false }
    }

    private static let symbolColumn: CGFloat = 32
}

// The machine's state: the download's ring drawn to its fraction, the machine while it sets up, a check mark once it
// is ready, each replacing the last.
struct WelcomeFinishHero: View {
    let finish: WelcomeJourney.Finish
    let first: WelcomeCreation?

    var body: some View {
        Image(systemName: symbol.name, variableValue: symbol.value)
            .resizable()
            .symbolVariableValueMode(.draw)
            .contentTransition(.symbolEffect(.replace))
            .symbolRenderingMode(.hierarchical)
            .scaledToFit()
            .frame(width: Self.size, height: Self.size)
            .animation(.smooth, value: symbol.name)
    }

    // No text style is as large as the moment's symbol (visual-design §5.1).
    static let size: CGFloat = 56

    private var symbol: (name: String, value: Double?) {
        switch finish {
        case .creating:
            if let first, first.kind == .downloading, let fraction = first.fraction {
                return ("arrow.down.circle", fraction)
            }
            return ("macwindow", nil)
        case .ready, .agentsReady, .noMachine: return ("checkmark.circle", nil)
        case .agentsCreating: return ("apple.terminal.on.rectangle", nil)
        case .failed: return ("exclamationmark.triangle", nil)
        }
    }
}

// A prompt to paste into the connected agent, selectable, with Copy.
struct WelcomeTryIt: View {
    let tryIt: WelcomeJourney.TryIt
    @State private var copied = false

    var body: some View {
        let prompt = WelcomeWords.prompt(tryIt.prompt)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: WelcomeWords.tryIt)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            WelcomeFooter(WelcomeWords.tryItIntro(tryIt.agent))
            GroupBox {
                HStack(spacing: 12) {
                    Text(verbatim: prompt)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("welcome.finish.prompt")
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                        copied = true
                        AccessibilityNotification.Announcement(WelcomeWords.copied).post()
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    } label: {
                        Label {
                            Text(verbatim: WelcomeWords.copy)
                        } icon: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome.finish.copyPrompt")
                }
                .padding(4)
            }
        }
    }
}

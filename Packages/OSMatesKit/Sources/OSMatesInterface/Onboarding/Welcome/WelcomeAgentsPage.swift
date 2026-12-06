import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Page 6: a Connect… per agent app found, a Mac app with its own icon, through Settings > Agents' model and sheet,
// which scrolls inside the window's height. Disconnect stays in Settings (ADR-0236 point 12).
struct WelcomeAgentsPage: View {
    let agents: AgentsStep
    // The sheet stays inside the window and scrolls, as the page is shorter than the sheet's form.
    let windowHeight: CGFloat

    private var model: AgentAppsModel { agents.apps }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WelcomeHeader(title: WelcomeWords.agentsTitle, lead: WelcomeWords.agentsLead)
            if agents.found.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    WelcomeBody(WelcomeWords.noAgentApp)
                    Link(destination: HelpLinks.agents) {
                        Text(verbatim: WelcomeWords.learnMore)
                    }
                    .accessibilityIdentifier("welcome.agents.learnMore")
                }
                .padding(.top, 4)
                .accessibilityIdentifier("welcome.agents.none")
            } else {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(Array(agents.found.enumerated()), id: \.element.id) { index, app in
                            if index > 0 {
                                Divider()
                            }
                            WelcomeAgentRow(app: app, canConnect: model.canConnect) {
                                Task { await app.isConnected ? agents.change(app) : agents.connect(app) }
                            }
                        }
                    }
                }
                .padding(.top, 4)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("welcome.agents.apps")
            }
            WelcomeFooter(WelcomeWords.agentsFooter)
        }
        .sheet(item: Binding(get: { model.sheet }, set: { if $0 == nil { model.cancel() } })) { _ in
            ConnectSheet()
                .environment(model)
                .frame(maxHeight: windowHeight > 0 ? windowHeight : nil)
        }
    }
}

struct WelcomeAgentRow: View {
    let app: AgentApp
    let canConnect: Bool
    let connect: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let application = app.application {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: application.path(percentEncoded: false)))
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "apple.terminal")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                }
            }
            .frame(width: Self.symbolColumn, height: Self.symbolColumn)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: app.name)
                    .font(.headline)
                if app.isConnected {
                    Label {
                        Text(verbatim: AgentAppWords.detail(of: app))
                    } icon: {
                        Image(systemName: "checkmark.circle")
                            .symbolRenderingMode(.hierarchical)
                            .transition(.symbolEffect(.drawOn))
                    }
                    .labelIconToTitleSpacing(4)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: AgentAppWords.detail(of: app))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            Button(action: connect) {
                Text(app.isConnected ? "Change…" : "Connect…", bundle: .module)
            }
            .controlSize(.large)
            .disabled(!canConnect)
            .accessibilityLabel(Text(verbatim: AgentAppWords.connect(app)))
            .accessibilityIdentifier("welcome.agents.\(app.id).connect")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .animation(.smooth, value: app.isConnected)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.agents.\(app.id)")
    }

    private static let symbolColumn: CGFloat = 32
}

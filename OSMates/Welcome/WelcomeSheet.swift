import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The first launch's one page on the library window: what OSMates is, its background service, a first machine, agents
// and what OSMates sends. Nothing to accept; the first machine goes online only at Create Debian Machine (ADR-0106),
// and reports go only once the person turns their switches on (ADR-0126, ADR-0154).
struct WelcomeSheet: View {
    @Environment(WelcomeModel.self) private var welcome
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library
    @Environment(ReportsModel.self) private var reports
    @Environment(BetaModel.self) private var beta: BetaModel?
    let chooseAnotherSystem: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                header
                WelcomePart("Background Service", systemImage: "gearshape.2") { service }
                    .accessibilityIdentifier("welcome.service")
                WelcomePart("Your First Machine", systemImage: "terminal") { machine }
                    .accessibilityIdentifier("welcome.machine")
                WelcomePart("Agents", systemImage: "link") { agents }
                if let beta {
                    WelcomePart("Beta Updates", systemImage: "arrow.down.circle") {
                        BetaConnectionView(model: beta, identifier: "welcome.beta")
                    }
                    .task { await beta.refresh() }
                }
                WelcomePart("What OSMates Sends", systemImage: "hand.raised") { privacy }
            }
            .padding(24)
            Divider()
            buttons
                .padding(16)
        }
        .frame(width: 540)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.sheet")
        .onAppear { welcome.appeared() }
        // The click ends before the sheet does.
        .onExitCommand {
            if !welcome.isCreating { welcome.close() }
        }
        .interactiveDismissDisabled(welcome.isCreating)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to OSMates")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Run Linux, macOS and Windows machines on this Mac, for you and your AI agents.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // The problem comes before its button, as VoiceOver reads it.
    @ViewBuilder private var service: some View {
        if let problem = registration.problem {
            Label(problem.explanation.description, systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
            if !problem.explanation.actions.isEmpty || registration.offersTryAgain {
                HStack { ServiceRegistrationButtons() }
            }
        } else if registration.isEnabled {
            Text(
                "Your machines run in OSMates' background service, which keeps them running after you quit OSMates. Settings > General turns it off."
            )
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Register OSMates' background service, which runs your machines while OSMates is closed.")
                .fixedSize(horizontal: false, vertical: true)
            ServiceRegistrationButtons()
        }
    }

    @ViewBuilder private var machine: some View {
        switch welcome.firstMachine {
        case .waitingForService:
            HStack(spacing: 8) {
                if registration.isEnabled {
                    ProgressView()
                        .controlSize(.small)
                    Text("Starting the background service…")
                } else {
                    Text("Register the background service to create a machine.")
                }
            }
            .foregroundStyle(.secondary)
        case .serviceProblem:
            Text("Needs the background service.")
                .foregroundStyle(.secondary)
        case .unavailable(let explanation):
            Label(explanation.description, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .offer(let name, let template):
            Text(
                "\(name): \(template.title) without a desktop, reached from Terminal or by agents. \(template.defaults.cpuCount) CPUs, \(CreationText.size(template.defaults.memorySize)) memory, \(CreationText.size(template.defaults.diskSize)) disk."
            )
            .fixedSize(horizontal: false, vertical: true)
            Text(
                "Its image is about \(CreationText.bytes(template.downloadSize)) and unpacks to about \(CreationText.bytes(template.unpackedSize)). OSMates downloads it when you create the machine, and starts the machine once it's ready."
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if welcome.isCreating {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking the room the machine needs…")
                }
                .foregroundStyle(.secondary)
            } else if let refusal = welcome.refusal {
                Label(refusal.description, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("welcome.refusal")
            }
        }
    }

    @ViewBuilder private var agents: some View {
        Text(
            "Using an AI agent? It connects through the osmates command and asks you on this Mac the first time it uses a machine."
        )
        .fixedSize(horizontal: false, vertical: true)
        Link("Connect an Agent", destination: HelpCommands.agentsGuide)
            .accessibilityIdentifier("welcome.agentsGuide")
    }

    @ViewBuilder private var privacy: some View {
        @Bindable var welcome = welcome
        Text("OSMates goes online for updates and for the systems you install.")
            .fixedSize(horizontal: false, vertical: true)
        if welcome.updateChecksAvailable {
            Toggle("Check for updates automatically", isOn: $welcome.checksForUpdates)
                .accessibilityIdentifier("welcome.updates")
        } else {
            Text("This build never checks for updates.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("welcome.noUpdates")
        }
        if !reports.isAvailable {
            Text("This build doesn't send reports.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("welcome.noReports")
        } else if reports.isManagedOff {
            Text("Your organization turned reports off for this Mac.")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("welcome.reportsManaged")
        } else {
            Text("It sends crash reports and usage statistics only if you turn them on, here or in Settings > Privacy.")
                .fixedSize(horizontal: false, vertical: true)
            if beta != nil {
                Text("Beta testers: please turn on Send crash reports, so every crash you hit reaches us.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("welcome.betaCrashReports")
            }
            Toggle(
                "Send crash reports",
                isOn: Binding(
                    get: { reports.sendsCrashReports }, set: { on in Task { await reports.setCrashReports(on) } })
            )
            .accessibilityIdentifier("welcome.crashReports")
            Toggle(
                "Send usage statistics",
                isOn: Binding(
                    get: { reports.sendsUsageStatistics },
                    set: { on in Task { await reports.setUsageStatistics(on) } })
            )
            .accessibilityIdentifier("welcome.usageStatistics")
        }
        HStack(spacing: 16) {
            Link("Privacy Policy", destination: HelpCommands.privacyPolicy)
                .accessibilityIdentifier("welcome.privacy")
            Link("Terms of Service", destination: HelpCommands.termsOfService)
                .accessibilityIdentifier("welcome.terms")
        }
    }

    // Create Debian Machine is the default while the library is empty; otherwise Done is.
    private var buttons: some View {
        HStack {
            Button("Choose Another System…", action: chooseAnotherSystem)
                .disabled(library.status == nil || welcome.isCreating)
                .accessibilityIdentifier("welcome.chooseSystem")
            Spacer()
            if welcome.createsByDefault {
                Button("Not Now", role: .cancel) { welcome.close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(welcome.isCreating)
                    .accessibilityIdentifier("welcome.notNow")
                create
                    .keyboardShortcut(.defaultAction)
            } else {
                create
                Button("Done") { welcome.close() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(welcome.isCreating)
                    .accessibilityIdentifier("welcome.done")
            }
        }
    }

    private var create: some View {
        Button {
            Task { await welcome.createFirstMachine() }
        } label: {
            if welcome.isCreating {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text("Create Debian Machine")
            }
        }
        .disabled(!canCreate)
        .accessibilityLabel("Create Debian Machine")
        .accessibilityIdentifier("welcome.create")
    }

    private var canCreate: Bool {
        guard case .offer = welcome.firstMachine else { return false }
        return !welcome.isCreating
    }
}

// One part of the welcome: a symbol, a heading and its lines.
private struct WelcomePart<Content: View>: View {
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringKey, systemImage: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }
}

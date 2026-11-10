import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The first launch's one sheet on the library window: a first machine, agents, updates and what OSMates sends, and the
// background service only when it needs the person. Nothing to accept; the first machine goes online only at Create
// Debian Machine (ADR-0106), and reports go only once the person turns their switches on (ADR-0126, ADR-0154).
public struct WelcomeView<ServiceActions: View, BetaConnection: View>: View {
    // The content scrolls in a smaller sheet.
    public static var minimumSize: CGSize { CGSize(width: 480, height: 420) }
    public static var idealSize: CGSize { CGSize(width: 540, height: 760) }

    @Environment(WelcomeModel.self) private var welcome
    @Environment(ServiceRegistration.self) private var registration
    @Environment(ReportsModel.self) private var reports
    @Environment(BetaModel.self) private var beta: BetaModel?
    private let icon: NSImage
    private let links: WelcomeLinks
    private let chooseAnotherSystem: () -> Void
    private let connectAgent: () -> Void
    private let serviceActions: () -> ServiceActions
    private let betaConnection: (BetaModel) -> BetaConnection

    // `icon` at the size the system gives it; the service's buttons, the beta's connection and Settings > Agents are the
    // app's.
    public init(
        icon: NSImage, links: WelcomeLinks, chooseAnotherSystem: @escaping () -> Void,
        connectAgent: @escaping () -> Void, @ViewBuilder serviceActions: @escaping () -> ServiceActions,
        @ViewBuilder betaConnection: @escaping (BetaModel) -> BetaConnection
    ) {
        self.icon = icon
        self.links = links
        self.chooseAnotherSystem = chooseAnotherSystem
        self.connectAgent = connectAgent
        self.serviceActions = serviceActions
        self.betaConnection = betaConnection
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                header
                if welcome.showsService {
                    service
                }
                firstMachine
                agents
                updates
                privacy
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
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
        Section {
            HStack(spacing: 12) {
                Image(nsImage: icon)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to OSMates", bundle: .module)
                        .font(.title2)
                        .accessibilityAddTraits(.isHeader)
                    Text(
                        "Run Linux, macOS and Windows machines on this Mac, for you and your AI agents.",
                        bundle: .module
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    // The problem before its buttons, as VoiceOver reads it.
    private var service: some View {
        Section {
            if let problem = registration.problem {
                ExplanationView(problem.explanation)
                if !problem.explanation.actions.isEmpty || registration.offersTryAgain {
                    HStack { serviceActions() }
                }
            } else {
                Text(
                    "Register OSMates’ background service, which runs your machines while OSMates is closed.",
                    bundle: .module)
                HStack { serviceActions() }
            }
        } header: {
            Text("Background Service", bundle: .module)
        }
        .accessibilityIdentifier("welcome.service")
    }

    private var firstMachine: some View {
        Section {
            switch welcome.firstMachine {
            case .waitingForService:
                if registration.isEnabled {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Starting the background service…", bundle: .module)
                    }
                    .accessibilityElement(children: .combine)
                } else {
                    Text("Register the background service to create a machine.", bundle: .module)
                }
            case .serviceProblem:
                Text("The machine needs the background service.", bundle: .module)
            case .unavailable(let explanation):
                ExplanationView(explanation)
            case .offer(let name, let template):
                offer(name, template)
            }
            Button(action: chooseAnotherSystem) {
                Text("Choose Another System…", bundle: .module)
            }
            .disabled(!welcome.canChooseAnotherSystem)
            .accessibilityIdentifier("welcome.chooseSystem")
        } header: {
            Text("First Machine", bundle: .module)
        } footer: {
            if case .offer = welcome.firstMachine {
                Text(
                    "You reach it from Terminal, and agents can use it. OSMates downloads its image when you create it, and starts it once it’s ready.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
        }
        .accessibilityIdentifier("welcome.machine")
    }

    @ViewBuilder private func offer(_ name: String, _ template: MachineTemplate) -> some View {
        ReadableRow(Text("Name", bundle: .module)) {
            Text(verbatim: name)
                .accessibilityIdentifier("welcome.machineName")
        }
        ReadableRow(Text("System", bundle: .module)) {
            Text("\(template.title), without a desktop", bundle: .module)
        }
        ReadableRow(Text("Resources", bundle: .module)) {
            Text(
                "\(template.defaults.cpuCount) CPUs, \(Formats.size(template.defaults.memorySize)) memory, \(Formats.size(template.defaults.diskSize)) disk",
                bundle: .module)
        }
        ReadableRow(Text("Download", bundle: .module)) {
            Text(
                "About \(Formats.fileSize(template.downloadSize)), \(Formats.fileSize(template.unpackedSize)) unpacked",
                bundle: .module)
        }
        if welcome.isCreating {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking the room the machine needs…", bundle: .module)
            }
            .accessibilityElement(children: .combine)
        } else if let refusal = welcome.refusal {
            ExplanationView(refusal)
                .accessibilityIdentifier("welcome.refusal")
        }
    }

    private var agents: some View {
        Section {
            Text(
                "Agents use machines through the osmates command. OSMates asks you before an agent touches a machine.",
                bundle: .module)
            Button(action: connectAgent) {
                Text("Connect an Agent…", bundle: .module)
            }
            .help(Text("Open Settings > Agents", bundle: .module))
            .accessibilityIdentifier("welcome.connectAgent")
        } header: {
            Text("Agents", bundle: .module)
        }
    }

    private var updates: some View {
        Section {
            if welcome.updateChecksAvailable {
                Toggle(isOn: Bindable(welcome).checksForUpdates) {
                    Text("Check for updates automatically", bundle: .module)
                }
                .accessibilityIdentifier("welcome.updates")
            } else {
                Text("This build never checks for updates.", bundle: .module)
                    .accessibilityIdentifier("welcome.noUpdates")
            }
            if let beta {
                betaConnection(beta)
                    .task { await beta.refresh() }
            }
        } header: {
            Text("Updates", bundle: .module)
        }
    }

    private var privacy: some View {
        Section {
            if !reports.isAvailable {
                Text("This build doesn’t send reports.", bundle: .module)
                    .accessibilityIdentifier("welcome.noReports")
            } else if reports.isManagedOff {
                Text("Your organization turned reports off for this Mac.", bundle: .module)
                    .accessibilityIdentifier("welcome.reportsManaged")
            } else {
                if beta != nil {
                    Text(
                        "Beta testers: please turn on Send crash reports, so every crash you hit reaches us.",
                        bundle: .module
                    )
                    .accessibilityIdentifier("welcome.betaCrashReports")
                }
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsCrashReports }, set: { on in Task { await reports.setCrashReports(on) } })
                ) {
                    Text("Send crash reports", bundle: .module)
                }
                .accessibilityIdentifier("welcome.crashReports")
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsUsageStatistics },
                        set: { on in Task { await reports.setUsageStatistics(on) } })
                ) {
                    Text("Send usage statistics", bundle: .module)
                }
                .accessibilityIdentifier("welcome.usageStatistics")
            }
        } header: {
            Text("Privacy", bundle: .module)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    "OSMates goes online for updates and for the systems you install. It sends crash reports and usage statistics only if you turn them on, here or in Settings > Privacy.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
                HStack(spacing: 16) {
                    Link(destination: links.privacyPolicy) {
                        Text("Privacy Policy", bundle: .module)
                    }
                    .accessibilityIdentifier("welcome.privacy")
                    Link(destination: links.termsOfService) {
                        Text("Terms of Service", bundle: .module)
                    }
                    .accessibilityIdentifier("welcome.terms")
                }
            }
        }
    }

    // Create Debian Machine is the default while the library is empty; otherwise Done is. Escape closes either way.
    private var buttons: some View {
        HStack {
            Spacer()
            if welcome.createsByDefault {
                Button(role: .cancel) {
                    welcome.close()
                } label: {
                    Text("Not Now", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(welcome.isCreating)
                .accessibilityIdentifier("welcome.notNow")
                create
                    .keyboardShortcut(.defaultAction)
            } else {
                create
                Button {
                    welcome.close()
                } label: {
                    Text("Done", bundle: .module)
                }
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
                Text("Create Debian Machine", bundle: .module)
            }
        }
        .disabled(!canCreate)
        .accessibilityLabel(Text("Create Debian Machine", bundle: .module))
        .accessibilityIdentifier("welcome.create")
    }

    private var canCreate: Bool {
        guard case .offer = welcome.firstMachine else { return false }
        return !welcome.isCreating
    }
}

public struct WelcomeLinks: Sendable {
    public var privacyPolicy: URL
    public var termsOfService: URL

    public init(privacyPolicy: URL, termsOfService: URL) {
        self.privacyPolicy = privacyPolicy
        self.termsOfService = termsOfService
    }
}

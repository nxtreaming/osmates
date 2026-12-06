import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Page 3: the first machine from the goal, through New Machine's model for each: its name, password, file, rules and
// room. A columns form with trailing labels, no grey boxes; Other Systems… and Customize… open New Machine on the
// window (ADR-0236 point 6, visual-design §8).
struct WelcomeMachinePage: View {
    let journey: WelcomeJourney
    let handlers: WelcomeHandlers
    @State private var choosesFile: FirstMachineStep.Creation?

    private var machine: FirstMachineStep { journey.machine }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            switch machine.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .accessibilityLabel(Text(verbatim: WelcomeWords.loadingSystems))
                    .accessibilityIdentifier("welcome.machine.loading")
            case .notAnswering(let problem):
                VStack(alignment: .leading, spacing: 12) {
                    WelcomeProblem(WelcomeWords.notAnswering, suggestion: problem?.problem.description)
                    Button(WelcomeWords.collectDiagnostics, action: handlers.collectDiagnostics)
                        .controlSize(.large)
                        .accessibilityIdentifier("welcome.machine.diagnostics")
                }
                .padding(.top, 24)
                .accessibilityIdentifier("welcome.machine.notAnswering")
            case .unavailable(let explanation):
                WelcomeProblem(
                    WelcomeWords.cannotVirtualize, suggestion: explanation.suggestion ?? explanation.problem.description
                )
                .padding(.top, 24)
                .accessibilityIdentifier("welcome.machine.unavailable")
            case .choosing, .checkingRoom, .refused:
                choosing
            case .created:
                if let failure = machine.failure {
                    failed(failure)
                } else {
                    created
                }
            }
        }
        .fileImporter(
            isPresented: Binding(get: { choosesFile != nil }, set: { if !$0 { choosesFile = nil } }),
            allowedContentTypes: choosesFile?.neededFile.map(Self.types) ?? []
        ) { result in
            guard case .success(let url) = result, let creation = choosesFile, let kind = creation.neededFile else {
                return
            }
            let opened = handlers.opened(url, [kind])
            Task { await machine.resume(creation, with: opened) }
        }
    }

    @ViewBuilder private var header: some View {
        if machine.phase == .created, let failure = machine.failure {
            WelcomeHeader(title: WelcomeWords.couldNotBeCreated(failure.name))
        } else if journey.goal == .agents {
            WelcomeHeader(title: WelcomeWords.agentsMachineTitle, lead: WelcomeWords.agentsMachineLead)
        } else {
            WelcomeHeader(title: WelcomeWords.desktopTitle, lead: WelcomeWords.desktopLead)
        }
    }

    @ViewBuilder private var choosing: some View {
        if !machine.inLibrary.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(machine.inLibrary, id: \.self) { name in
                    inLibrary(name)
                }
            }
            .padding(.top, 24)
        }
        VStack(alignment: .leading, spacing: 16) {
            if let desktop = machine.desktop, let form = machine.desktopForm, journey.goal.includesDesktop {
                WelcomeDesktopForm(
                    journey: journey, desktop: desktop, form: form, handlers: handlers)
            } else if let agents = machine.offers.first(where: { $0.role == .agents }) {
                WelcomeAgentsMachineForm(offer: agents)
            }
            if case .refused(let explanation) = machine.phase {
                WelcomeProblem(explanation)
                    .accessibilityIdentifier("welcome.machine.refused")
            }
            Button(WelcomeWords.otherSystems) { handlers.otherSystems(nil) }
                .buttonStyle(.link)
                .accessibilityIdentifier("welcome.machine.other")
        }
        .padding(.top, 24)
        .disabled(machine.phase == .checkingRoom)
        // An ISO on Windows' page is its installation file; any other file opens New Machine with it.
        .dropDestination(for: URL.self, isEnabled: machine.phase != .checkingRoom) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return }
            if machine.desktop?.availability == .needsFile(.iso), url.pathExtension.lowercased() == "iso" {
                let opened = handlers.opened(url, [.iso])
                Task { await machine.desktopForm?.chooseFile(opened) }
            } else {
                handlers.otherSystems(url)
            }
        }
    }

    private var created: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(machine.creations.filter { $0.state != .gone }) { creation in
                inLibrary(creation.name)
            }
        }
        .padding(.top, 24)
    }

    private func failed(_ failure: FirstMachineStep.Creation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .failed(let explanation) = failure.state {
                WelcomeProblem(explanation)
                    .accessibilityIdentifier("welcome.machine.failure")
            }
            if failure.neededFile != nil {
                Button(WelcomeWords.chooseFileAndResume) { choosesFile = failure }
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome.machine.chooseFile")
            }
        }
        .padding(.top, 16)
    }

    private func inLibrary(_ name: String) -> some View {
        HStack(spacing: 12) {
            WelcomeReachedLabel(WelcomeWords.inLibrary(name))
            Spacer(minLength: 12)
            Button(WelcomeWords.showInLibrary) { handlers.showInLibrary(name) }
                .controlSize(.large)
                .accessibilityLabel(Text(verbatim: WelcomeWords.showInLibrary(name)))
                .accessibilityIdentifier("welcome.machine.show.\(name)")
        }
    }

    static func types(_ kind: InstallationFileKind) -> [UTType] {
        kind == .diskImage ? [.diskImage, .data] : [kind.contentType]
    }
}

// A desktop: the system, Linux's desktop, Windows' ISO or macOS' version, then the machine's name and account, what
// it uses, and with Both the template for agents.
struct WelcomeDesktopForm: View {
    let journey: WelcomeJourney
    let desktop: FirstMachineOffer
    @Bindable var form: MachineCreatorModel
    let handlers: WelcomeHandlers
    @State private var choosesISO = false
    @FocusState private var field: Field?

    enum Field: Hashable {
        case name, password
    }

    private var machine: FirstMachineStep { journey.machine }

    private var desktops: [FirstMachineOffer] {
        machine.offers.filter { $0.role == .desktop }
    }

    private var systems: [GuestOperatingSystem] {
        desktops.reduce(into: []) { systems, offer in
            if !systems.contains(offer.template.system) {
                systems.append(offer.template.system)
            }
        }
    }

    private var agents: FirstMachineOffer? {
        journey.goal == .both ? machine.offers.first { $0.role == .agents } : nil
    }

    // macOS 27 on a Mac before macOS 26.6: the rows stay, off, so the label column keeps its place.
    private var cannotCreate: Bool {
        if case .needsMacOS = desktop.availability { true } else { false }
    }

    // macOS before macOS 27 on the Mac: Setup Assistant makes the account in the machine's window.
    private var accountInSetupAssistant: Bool {
        desktop.template.system == .macOS && !desktop.asksPassword
    }

    var body: some View {
        Form {
            LabeledContent {
                WelcomeValueStack {
                    Picker(selection: systemSelection) {
                        ForEach(systems, id: \.self) { system in
                            Text(verbatim: WelcomeWords.systemName(system)).tag(system)
                        }
                    } label: {
                        Text(verbatim: WelcomeWords.system)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("welcome.machine.system")
                    if desktop.template.system == .windows, let detail = WelcomeWords.offerDetail(desktop) {
                        WelcomeFormDetail(detail)
                    } else if desktop.template.system == .macOS, let detail = WelcomeWords.macOSDetail(desktop) {
                        WelcomeFormDetail(detail)
                            .accessibilityIdentifier("welcome.machine.macOSDetail")
                    }
                }
            } label: {
                Text(verbatim: WelcomeWords.system)
            }
            switch desktop.template.system {
            case .linux, .freeBSD:
                linuxRow
            case .windows:
                isoRow
            case .macOS:
                if !cannotCreate {
                    versionRow
                }
            }
            Group {
                nameRows
                LabeledContent {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: WelcomeWords.resources(resources))
                        Button(WelcomeWords.customize) { handlers.customize(form) }
                            .accessibilityIdentifier("welcome.machine.customize")
                    }
                    .padding(.bottom, 4)
                } label: {
                    Text(verbatim: WelcomeWords.uses)
                }
                if let agents {
                    agentsRow(agents)
                }
            }
            .disabled(cannotCreate)
        }
        .formStyle(.columns)
        .controlSize(.large)
        .defaultFocus($field, desktop.asksPassword ? .password : .name)
        .fileImporter(isPresented: $choosesISO, allowedContentTypes: [InstallationFileKind.iso.contentType]) {
            result in
            guard case .success(let url) = result else { return }
            let opened = handlers.opened(url, [.iso])
            Task { await form.chooseFile(opened) }
        }
    }

    private var systemSelection: Binding<GuestOperatingSystem> {
        Binding {
            desktop.template.system
        } set: { system in
            guard system != desktop.template.system, let offer = desktops.first(where: { $0.template.system == system })
            else { return }
            Task { await machine.choose(offer) }
        }
    }

    private var typedPassword: Bool {
        !form.password.isEmpty || !form.passwordConfirmation.isEmpty
    }

    private var resources: MachineResources {
        MachineResources(cpuCount: form.cpuCount, memorySize: form.memorySize, diskSize: form.diskSize)
    }

    private var linuxRow: some View {
        LabeledContent {
            WelcomeValueStack {
                Picker(
                    selection: Binding(
                        get: { desktop.id },
                        set: { id in
                            guard let offer = desktops.first(where: { $0.id == id }) else { return }
                            Task { await machine.choose(offer) }
                        })
                ) {
                    ForEach(desktops.filter { $0.template.system == .linux }) { offer in
                        Text(verbatim: WelcomeWords.desktopName(offer)).tag(offer.id)
                    }
                } label: {
                    Text(verbatim: WelcomeWords.desktop)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("welcome.machine.desktop")
                if let detail = WelcomeWords.offerDetail(desktop) {
                    WelcomeFormDetail(detail)
                        .accessibilityIdentifier("welcome.machine.desktopDetail")
                }
            }
        } label: {
            Text(verbatim: WelcomeWords.desktop)
        }
    }

    private var isoRow: some View {
        LabeledContent {
            WelcomeValueStack {
                HStack(spacing: 12) {
                    Text(verbatim: form.installationFile?.name ?? WelcomeWords.none)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(WelcomeWords.chooseISO) { choosesISO = true }
                        .disabled(form.isInspecting)
                        .accessibilityIdentifier("welcome.machine.chooseISO")
                }
                if form.isInspecting {
                    ProgressView()
                        .controlSize(.small)
                }
                // The detail line and Create Machine already say an ISO is needed; a refused file says why here.
                ProblemLabels(form.problems(for: .installationFile).filter { $0.reason != .installationFileRequired })
                Link(destination: OSMatesLink.windowsArm64Download.url) {
                    Text(verbatim: WelcomeWords.downloadFromMicrosoft)
                }
                .accessibilityIdentifier("welcome.machine.downloadWindows")
            }
        } label: {
            Text(verbatim: WelcomeWords.installationFile)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return }
            let opened = handlers.opened(url, [.iso])
            Task { await form.chooseFile(opened) }
        }
        .dropConfiguration { _ in .oneFile }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.machine.iso")
    }

    private var versionRow: some View {
        LabeledContent {
            if machine.appleDidNotAnswer {
                HStack(spacing: 12) {
                    Text(verbatim: WelcomeWords.appleDidNotAnswer)
                    Button(WelcomeWords.title(of: .tryAgain)) { Task { await machine.askApple() } }
                        .accessibilityIdentifier("welcome.machine.askApple")
                }
            } else if let image = form.latestRestoreImage {
                Text(verbatim: WelcomeWords.newestMacOS(image.version))
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: WelcomeWords.askingApple)
                }
                .accessibilityElement(children: .combine)
            }
        } label: {
            Text(verbatim: WelcomeWords.version)
        }
    }

    @ViewBuilder private var nameRows: some View {
        LabeledContent {
            WelcomeValueStack {
                TextField(text: $form.name) {
                    Text(verbatim: WelcomeWords.machineName)
                }
                .labelsHidden()
                .focused($field, equals: .name)
                .accessibilityIdentifier("welcome.machine.name")
                ProblemLabels(form.problems(for: .name))
                if accountInSetupAssistant {
                    WelcomeFormDetail(WelcomeWords.setupAssistantAccount)
                }
            }
        } label: {
            Text(verbatim: WelcomeWords.machineName)
        }
        if !accountInSetupAssistant {
            LabeledContent {
                Text(verbatim: form.user)
                    .accessibilityIdentifier("welcome.machine.user")
            } label: {
                Text(verbatim: WelcomeWords.user)
            }
        }
        if form.takesPassword {
            LabeledContent {
                WelcomeValueStack {
                    SecureField(text: $form.password) {
                        Text(verbatim: WelcomeWords.password)
                    }
                    .labelsHidden()
                    .focused($field, equals: .password)
                    .accessibilityIdentifier("welcome.machine.password")
                    // Create waits for a password; its problems show once the person types one.
                    if typedPassword {
                        ProblemLabels(form.problems(for: .password))
                    }
                }
            } label: {
                Text(verbatim: WelcomeWords.password)
            }
            LabeledContent {
                WelcomeValueStack {
                    SecureField(text: $form.passwordConfirmation) {
                        Text(verbatim: WelcomeWords.verify)
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("welcome.machine.verify")
                    if typedPassword {
                        ProblemLabels(form.problems(for: .passwordConfirmation))
                    }
                    WelcomeFormDetail(WelcomeWords.passwordDetail(linux: desktop.template.system == .linux))
                }
            } label: {
                Text(verbatim: WelcomeWords.verify)
            }
        }
    }

    private func agentsRow(_ agents: FirstMachineOffer) -> some View {
        let title = WelcomeWords.alsoForAgents(agents.template.title)
        let detail = WelcomeWords.agentsDetail(
            sharesDownload: desktop.template.image == agents.template.image,
            download: agents.download)
        return LabeledContent {
            Toggle(isOn: Bindable(machine).alsoForAgents) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                    WelcomeFormDetail(detail)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityHint(Text(verbatim: detail))
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("welcome.machine.agents")
        } label: {
            Text(verbatim: WelcomeWords.forYourAgents)
        }
    }
}

// The template for agents: what it is, downloads and uses for each copy, and that it has no window.
struct WelcomeAgentsMachineForm: View {
    let offer: FirstMachineOffer

    var body: some View {
        Form {
            LabeledContent {
                Text(verbatim: offer.template.title)
            } label: {
                Text(verbatim: WelcomeWords.system)
            }
            if let download = offer.download {
                LabeledContent {
                    Text(verbatim: WelcomeWords.about(download))
                } label: {
                    Text(verbatim: WelcomeWords.download)
                }
            }
            LabeledContent {
                WelcomeValueStack {
                    Text(verbatim: WelcomeWords.copyResources(offer.template.defaults))
                    WelcomeFormDetail(WelcomeWords.agentsMachineFooter)
                }
            } label: {
                Text(verbatim: WelcomeWords.eachCopyUses)
            }
        }
        .formStyle(.columns)
        .accessibilityIdentifier("welcome.machine.agentsForm")
    }
}

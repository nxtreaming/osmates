import OSMatesDomain
import OSMatesPresentation
import OSMatesSBOM
import SwiftUI

// Help > Acknowledgments, from the bundle's SPDX document alone (ADR-0087).
struct AcknowledgmentsWindow: View {
    static let id = "acknowledgments"

    @State private var model = AcknowledgmentsModel(
        folder: Bundle.main.resourceURL?.appending(path: "Acknowledgments") ?? URL(filePath: "/"))

    var body: some View {
        Group {
            if let problem = model.problem {
                ContentUnavailableView(
                    "No Acknowledgments", systemImage: "doc.questionmark",
                    description: Text(verbatim: problem.description))
            } else {
                AcknowledgmentsView(model: model)
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .onAppear { model.load() }
    }
}

struct AcknowledgmentsView: View {
    @Bindable var model: AcknowledgmentsModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(model.groups) { group in
                    Section(group.section.title) {
                        ForEach(group.components) { component in
                            ComponentRow(component: component)
                                .tag(component.id)
                        }
                    }
                }
            }
            .accessibilityIdentifier("acknowledgments.list")
            .overlay {
                if model.acknowledgments != nil, model.groups.isEmpty {
                    ContentUnavailableView.search(text: model.query)
                }
            }
            .searchable(text: $model.query, placement: .sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 270)
        } detail: {
            if let component = model.selected {
                ComponentDetail(component: component, notices: model.notices)
            } else {
                ContentUnavailableView(
                    "No Component Selected", systemImage: "shippingbox",
                    description: Text("Select a component to see its license and notices."))
            }
        }
        .task(id: model.selected?.id) { await model.loadNotices() }
    }
}

private struct ComponentRow: View {
    let component: Acknowledgments.Component

    var body: some View {
        HStack {
            Text(component.name)
                .layoutPriority(1)
            Spacer()
            if let version = component.version {
                // A commit, such as mingw-w64's, is 40 characters.
                Text(version)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ComponentDetail: View {
    let component: Acknowledgments.Component
    let notices: AcknowledgmentsModel.Notices

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(component.name)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                if let version = component.versionText {
                    Text(version)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                row("License") {
                    Text(component.license)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("license")
                }
                row("Copyright") {
                    Text(component.copyright ?? String(localized: "In the notice"))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("copyright")
                }
                row("Used in") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(component.usages, id: \.self) { Text($0.phrase) }
                    }
                }
                if let homepage = component.homepage {
                    row("Website") { WebLink(url: homepage, identifier: "website") }
                }
                if let source = component.source, source != component.homepage {
                    row("Source") { WebLink(url: source, identifier: "source") }
                }
            }
            Divider()
            switch notices {
            case .loaded(let owner, let list) where owner == component.id:
                NoticeTextView(key: owner, notices: list)
            case .none, .loading, .loaded:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let problem):
                ContentUnavailableView(
                    "No Notice", systemImage: "exclamationmark.triangle",
                    description: Text(verbatim: problem.description))
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row<Value: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            value()
        }
    }
}

private struct WebLink: View {
    let url: URL
    let identifier: String

    var body: some View {
        Link(destination: url) {
            Text(verbatim: (url.host(percentEncoded: false) ?? "") + url.path(percentEncoded: false))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(url.absoluteString)
        .accessibilityIdentifier(identifier)
    }
}

extension Acknowledgments.Section {
    var title: LocalizedStringKey {
        switch self {
        case .osmates: "OSMates"
        case .agents: "Guest Agents"
        case .answerDisc: "Windows Answer Disc"
        case .downloaded: "Downloaded on First Use"
        }
    }
}

extension Acknowledgments.Usage {
    var phrase: LocalizedStringKey {
        switch self {
        case .linkedIntoOSMates: "Built into OSMates"
        case .loadedByOSMates: "Loaded by OSMates as a framework"
        case .inOSMates: "Included in OSMates"
        case .linkedIntoAgent(.linux): "Built into the guest agent for Linux"
        case .linkedIntoAgent(.macOS): "Built into the guest agent for macOS"
        case .linkedIntoAgent(.windows): "Built into the guest agent for Windows"
        case .onAnswerDisc: "On the answer disc of new Windows machines"
        case .downloadedOnFirstUse: "Downloaded when a machine first needs it"
        }
    }
}

extension Acknowledgments.Component {
    // A component nobody pins, such as EDK2, is its supplier's current build.
    var versionText: String? {
        if let version { return version }
        guard usages.contains(.downloadedOnFirstUse), let supplier else { return nil }
        return String(localized: "\(supplier)'s current build")
    }
}

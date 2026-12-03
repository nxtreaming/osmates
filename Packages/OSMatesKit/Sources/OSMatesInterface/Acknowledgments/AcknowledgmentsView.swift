import AppKit
import OSMatesDomain
import OSMatesPresentation
import OSMatesSBOM
import SwiftUI

// Help > Acknowledgments, from the bundle's SPDX document alone: the components by section, searched word by word, and
// the selected one's facts above its notices (ADR-0087, ADR-0155 point 16).
public struct AcknowledgmentsView: View {
    public static let idealSize = CGSize(width: 820, height: 560)
    public static let minimumSize = CGSize(width: 640, height: 400)

    @Bindable private var model: AcknowledgmentsModel
    @FocusState private var searchFocused: Bool
    @State private var columns = NavigationSplitViewVisibility.automatic

    public init(model: AcknowledgmentsModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if let problem = model.problem {
                ContentUnavailableView(
                    AcknowledgmentsWords.unavailable, systemImage: "doc.questionmark",
                    description: Text(verbatim: problem.description))
            } else {
                components
            }
        }
        .frame(minWidth: Self.minimumSize.width, minHeight: Self.minimumSize.height)
    }

    private var components: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $model.selection) {
                ForEach(model.groups) { group in
                    Section(AcknowledgmentsWords.title(of: group.section)) {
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
            .searchable(text: $model.query, placement: .sidebar, prompt: AcknowledgmentsWords.searchPrompt)
            .searchFocused($searchFocused)
            .navigationSplitViewColumnWidth(min: 220, ideal: 270)
        } detail: {
            if let component = model.selected {
                ComponentDetail(component: component, notices: model.notices)
            } else {
                ContentUnavailableView(
                    AcknowledgmentsWords.noComponent, systemImage: "shippingbox",
                    description: Text(AcknowledgmentsWords.noComponentDescription))
            }
        }
        .focusedSceneValue(\.find, FindAction { searchFocused = true })
        .focusedSceneValue(\.sidebarVisibility, $columns)
        .task(id: model.selected?.id) { await model.loadNotices() }
    }
}

private struct ComponentRow: View {
    let component: Acknowledgments.Component

    var body: some View {
        LabeledContent {
            if let version = component.version {
                // A commit, such as mingw-w64's, is 40 characters.
                Text(verbatim: version)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } label: {
            Text(verbatim: component.name)
                .layoutPriority(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: component.name))
        .accessibilityValue(Text(verbatim: component.version ?? ""))
    }
}

// A notice runs to 1.4 MB: it scrolls on its own, under the facts, in a split the person can drag.
private struct ComponentDetail: View {
    let component: Acknowledgments.Component
    let notices: AcknowledgmentsModel.Notices

    var body: some View {
        VSplitView {
            Form {
                Section {
                    if let version = AcknowledgmentsWords.version(of: component) {
                        LabeledContent(AcknowledgmentsWords.versionLabel) {
                            Text(verbatim: version)
                                .textSelection(.enabled)
                        }
                    }
                    LabeledContent(AcknowledgmentsWords.license) {
                        Text(verbatim: component.license)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("license")
                    }
                    LabeledContent(AcknowledgmentsWords.copyright) {
                        Text(verbatim: component.copyright ?? AcknowledgmentsWords.inTheNotice)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("copyright")
                    }
                    LabeledContent(AcknowledgmentsWords.usedIn) {
                        VStack(alignment: .trailing) {
                            ForEach(component.usages, id: \.self) { Text(AcknowledgmentsWords.phrase(of: $0)) }
                        }
                    }
                    if let homepage = component.homepage {
                        LabeledContent(AcknowledgmentsWords.website) { WebLink(url: homepage, identifier: "website") }
                    }
                    if let source = component.source, source != component.homepage {
                        LabeledContent(AcknowledgmentsWords.source) { WebLink(url: source, identifier: "source") }
                    }
                } header: {
                    Text(verbatim: component.name)
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 160, idealHeight: 260)
            notice
                .frame(minHeight: 120, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var notice: some View {
        switch notices {
        case .loaded(let owner, let list) where owner == component.id:
            NoticeTextView(key: owner, notices: list)
        case .none, .loading, .loaded:
            ProgressView(AcknowledgmentsWords.loadingNotice)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let problem):
            ContentUnavailableView(
                AcknowledgmentsWords.noNotice, systemImage: "exclamationmark.triangle",
                description: Text(verbatim: problem.description))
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

import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

public struct BetaConnectionView: View {
    let model: BetaModel
    // The surface's, such as `settings.updates.beta` or `welcome.beta`; each part adds its own name.
    let identifier: String
    @State private var asksToDisconnect = false

    public init(model: BetaModel, identifier: String) {
        self.model = model
        self.identifier = identifier
    }

    public var body: some View {
        LabeledContent {
            button
        } label: {
            status
                .accessibilityIdentifier("\(identifier).status")
            if let access = SettingsWords.access(model.status) {
                Text(verbatim: access)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("\(identifier).access")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .confirmationDialog(
            Text("Disconnect beta updates?", bundle: .module), isPresented: $asksToDisconnect,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await model.disconnect() }
            } label: {
                Text("Disconnect", bundle: .module)
            }
        } message: {
            Text("This Mac gets no beta update until you connect it again.", bundle: .module)
        }
        if let failure = model.failure.flatMap(SettingsWords.beta) {
            Label {
                Text(verbatim: failure)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "xmark.octagon.fill")
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("\(identifier).failure")
        }
    }

    private var status: Text {
        switch model.status {
        case .checking: Text("Checking beta access…", bundle: .module)
        case .notConnected: Text("Beta updates come to a Mac connected with your Discord account.", bundle: .module)
        case .connected(let membership): Text("Connected as \(membership.name)", bundle: .module)
        case .ended, .unchecked: Text("Connected", bundle: .module)
        }
    }

    @ViewBuilder private var button: some View {
        if model.isBusy || model.status == .checking {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text("Checking the Connection", bundle: .module))
        } else {
            switch model.status {
            case .notConnected:
                Button {
                    Task { await model.connect() }
                } label: {
                    Text("Connect…", bundle: .module)
                }
                .accessibilityIdentifier("\(identifier).connect")
            case .connected, .ended, .unchecked:
                Button {
                    asksToDisconnect = true
                } label: {
                    Text("Disconnect…", bundle: .module)
                }
                .accessibilityIdentifier("\(identifier).disconnect")
            case .checking:
                EmptyView()
            }
        }
    }
}

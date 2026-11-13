import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The footer of a control the organization's profile manages, as System Settings marks a managed setting; the key's
// name is in the refusal, `osmates policy` and MCP (ADR-0195).
public struct ManagedFooter: View {
    private let identifier: String

    public init(identifier: String) {
        self.identifier = identifier
    }

    public var body: some View {
        Label {
            Text("Managed by your organization.", bundle: .module)
        } icon: {
            Image(systemName: "building.2")
                .accessibilityHidden(true)
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("\(identifier).managed")
    }
}

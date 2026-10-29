import OSMatesDomain
import SwiftUI

// Shared by the question's sheet and the grant editor (ADR-0077 point 7, ADR-0107 point 4).
struct ScopeToggles: View {
    let offered: [AgentScope]
    let administrator: String?
    @Binding var scopes: Set<AgentScope>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(offered, id: \.self) { scope in
                Toggle(isOn: binding(for: scope)) {
                    Text(AgentText.scope(scope, administrator: administrator))
                }
                .accessibilityIdentifier("scope.\(scope.rawValue)")
            }
        }
    }

    private func binding(for scope: AgentScope) -> Binding<Bool> {
        Binding(
            get: { scopes.contains(scope) },
            set: { isOn in
                if isOn {
                    scopes.insert(scope)
                } else {
                    scopes.remove(scope)
                }
            })
    }
}

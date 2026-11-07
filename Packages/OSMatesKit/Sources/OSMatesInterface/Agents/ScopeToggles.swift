import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The Agent Question window's and the grant editor's scopes, in the domain's order, each toggle read as its whole
// sentence; with `lasting`, a scope given already shows until when (ADR-0077 point 7, ADR-0107 point 4).
struct ScopeToggles: View {
    let offered: [AgentScope]
    let administrator: String?
    @Binding var scopes: Set<AgentScope>
    var lasting: [AgentScope: PermissionsModel.Lasting] = [:]

    var body: some View {
        ForEach(offered, id: \.self) { scope in
            Toggle(isOn: binding(for: scope)) {
                Text(verbatim: AgentWords.scope(scope, administrator: administrator))
                if let lasting = lasting[scope], scopes.contains(scope) {
                    Text(verbatim: AgentWords.lasting(lasting))
                }
            }
            .accessibilityIdentifier("scope.\(scope.rawValue)")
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

// The program's own icon, or its app's, at the size of a list's icon.
struct ClientIcon: View {
    static let size: CGFloat = 32
    let executable: String?

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: Self.iconPath(executable)))
            .resizable()
            .scaledToFit()
            .frame(width: Self.size, height: Self.size)
            .accessibilityHidden(true)
    }

    static func iconPath(_ executable: String?) -> String {
        guard let executable else { return "/System/Applications/Utilities/Terminal.app" }
        if let range = executable.range(of: ".app/Contents/MacOS/") {
            return String(executable[..<range.lowerBound]) + ".app"
        }
        return executable
    }
}

import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Opens at the last section; the scene is not restored at launch (ADR-0107 point 1).
struct AgentsWindow: View {
    static let id = "agents"
    static let sectionKey = "AgentsSection"

    @Environment(WindowRequests.self) private var requests
    @Environment(ActivityModel.self) private var activity
    @Environment(RecordingsModel.self) private var recordings
    @AppStorage(Self.sectionKey) private var section = AgentsSection.apps

    var body: some View {
        NavigationSplitView {
            List(
                AgentsSection.allCases, id: \.self,
                selection: Binding(get: { section }, set: { if let chosen = $0 { section = chosen } })
            ) { section in
                Label(AgentText.section(section), systemImage: AgentText.symbol(section))
                    .accessibilityIdentifier("agents.section.\(section.rawValue)")
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 240)
        } detail: {
            switch section {
            case .apps: AppsView()
            case .permissions: PermissionsView()
            case .activity: ActivityView()
            case .recordings: RecordingsView()
            }
        }
        .navigationTitle(AgentText.section(section))
        .frame(minWidth: 800, minHeight: 520)
        .onChange(of: requests.agents, initial: true) { _, asked in
            guard asked != nil, let request = requests.takeAgents() else { return }
            section = request.section
            switch request.section {
            case .activity: activity.show(machine: request.machine)
            case .recordings: recordings.machine = request.machine
            case .apps, .permissions: break
            }
        }
    }
}

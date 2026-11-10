import OSMatesApplication
import OSMatesDomain
import SwiftUI

// osmatesd's ports, which a machine's windows and the Agents window build their models with.
struct DaemonServices {
    let service: any VirtualMachineService
    let jobs: any JobService
    let recordings: any RecordingService
    let access: any AgentAccessService
    let audit: any AuditService
    let credentials: any CredentialService
}

extension EnvironmentValues {
    @Entry var daemon: DaemonServices?
}

// A machine's window retries on its own, so it passes no retry; the Agents sections offer Try Again (ADR-0107).
struct DaemonUnavailableView: View {
    let problem: any Error
    var retry: (() async -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("OSMates Is Not Running", systemImage: "exclamationmark.triangle")
        } description: {
            Text(Explanation(problem).description)
        } actions: {
            if let retry {
                Button("Try Again") { Task { await retry() } }
            }
        }
    }
}

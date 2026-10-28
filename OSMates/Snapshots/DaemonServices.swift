import OSMatesApplication
import OSMatesDomain
import SwiftUI

// osmatesd's ports, which a machine's windows build their models with.
struct DaemonServices {
    let service: any VirtualMachineService
    let jobs: any JobService
    let recordings: any RecordingService
}

extension EnvironmentValues {
    @Entry var daemon: DaemonServices?
}

// A machine's window while osmatesd does not answer, as while it restarts; its model tries again meanwhile.
struct DaemonUnavailableView: View {
    let problem: any Error

    var body: some View {
        ContentUnavailableView {
            Label("OSMates Is Not Running", systemImage: "exclamationmark.triangle")
        } description: {
            Text(Explanation(problem).description)
        }
    }
}

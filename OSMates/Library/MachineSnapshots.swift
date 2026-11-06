import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Its model follows the selected machine and waits without an alert while osmatesd does not answer (ADR-0079).
struct MachineSnapshots: View {
    let machine: VirtualMachineID
    @Environment(\.daemon) private var daemon
    @State private var model: SnapshotsModel?

    var body: some View {
        Group {
            if let model, model.isLoaded, model.machine == machine {
                SnapshotBrowser(model: model)
            } else if let problem = model?.connectionProblem {
                DaemonUnavailableView(problem: problem)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: machine) {
            guard let daemon else { return }
            let model = SnapshotsModel(machine: machine, service: daemon.service, jobs: daemon.jobs)
            self.model = model
            await model.run()
        }
    }
}

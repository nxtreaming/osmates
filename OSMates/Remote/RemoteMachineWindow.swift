import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import OSMatesVideo
import SwiftUI

// A paired Mac's machine in a window of this Mac, opened from Remote Macs. The view's socket comes through this Mac's
// osmates-remoted, which parsed every message on it, and Sign In and control go on the Mac's events connection
// (ADR-0151 point 5, ADR-0174).
struct RemoteMachineWindow: View {
    static let id = "remote-machine"

    struct Key: Codable, Hashable, Sendable {
        var mac: RemoteDeviceID
        var machine: VirtualMachineID
    }

    let key: Key
    let connector: any RemoteMacConnector
    @Environment(RemoteMacsModel.self) private var remoteMacs
    @State private var session: RemoteWindowSession?

    var body: some View {
        Group {
            if let session {
                RemoteMachineView(model: session.model, openAgain: { Task { await session.model.open() } }) {
                    RemoteDisplay(
                        view: session.display,
                        help: RemoteMachineWords.displayHelp(releasesWithChord: session.capture.releasesWithChord))
                }
            } else {
                ContentUnavailableView {
                    Label(RemoteMachineWords.notListed, systemImage: "questionmark.square.dashed")
                } description: {
                    Text(RemoteMachineWords.notListedDescription)
                }
            }
        }
        .task {
            guard session == nil, let found = found else { return }
            let session = RemoteWindowSession(
                mac: found.mac, machine: found.machine, connector: connector,
                remoteMacs: remoteMacs)
            self.session = session
            await session.model.open()
        }
        .onChange(of: found?.machine) { _, machine in
            if let machine {
                session?.model.update(machine)
            }
        }
        .onDisappear {
            session?.close()
            session = nil
        }
    }

    private var found: (mac: RemoteMacsModel.Mac, machine: RemoteMachine)? {
        guard let mac = remoteMacs.macs.first(where: { $0.id == key.mac }),
            let machine = mac.machines.first(where: { $0.id == key.machine })
        else { return nil }
        return (mac, machine)
    }
}

// One window's view, its decoder on the window's layer, and its capture.
@MainActor
final class RemoteWindowSession {
    let display = RemoteDisplayView()
    let model: RemoteMachineModel
    let capture: RemoteInputCapture
    private let decoder: RendererFrames

    init(
        mac: RemoteMacsModel.Mac, machine: RemoteMachine, connector: any RemoteMacConnector,
        remoteMacs: RemoteMacsModel
    ) {
        let decoder = RendererFrames.showing(in: display.videoLayer)
        self.decoder = decoder
        let (macID, machineID) = (mac.id, machine.id)
        model = RemoteMachineModel(
            machine: machine, on: mac.name,
            connection: RemoteMachineModel.Connection(
                open: {
                    let (_, socket) = try await connector.connectRemoteMac(
                        RemoteMacRequest(mac: macID.rawValue, route: .view(machine: machineID.description)))
                    return ViewSocket(socket)
                },
                decoder: decoder,
                signIn: { locked in try await remoteMacs.signIn(machineID, on: macID, assumingLocked: locked) },
                control: { change in try await remoteMacs.control(change, of: machineID, on: macID) }))
        capture = RemoteInputCapture(view: display, model: model)
    }

    func close() {
        capture.end()
        model.close()
        let decoder = decoder
        Task { await decoder.end() }
    }
}

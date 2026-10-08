// osmatesd: the per-user LaunchAgent; launchd starts it on the first message to its Mach service.

import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesImages
import OSMatesPlatform
import OSMatesStorage
import OSMatesVmnet
import OSMatesXPC
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "daemon")

// The daemon runs from OSMates.app/Contents/Helpers, next to the worker app.
guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
    logger.fault("osmatesd cannot locate its own executable")
    exit(EXIT_FAILURE)
}
let workerApplication = executable.deletingLastPathComponent().appending(path: "OSMatesWorker.app")
// A build without the agents still makes machines; they just have no agent (ADR-0016, ADR-0028).
let resources = executable.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
let guestAgents = ["osmates-agent-linux-arm64", "osmates-agent-windows-arm64.exe"].map { name -> URL? in
    let agent = resources.appending(path: name)
    guard FileManager.default.fileExists(atPath: agent.path) else {
        logger.error("The guest agent is missing from \(agent.path, privacy: .public)")
        return nil
    }
    return agent
}

let networks = VmnetNetworkProvider()
let library = MachineLibrary(
    store: FileMachineStore(guestAgent: guestAgents[0], windowsGuestAgent: guestAgents[1]),
    images: ImageCache(),
    restoreImages: RestoreImages(),
    secrets: KeychainSecretStore(),
    resolvers: SystemResolvers(),
    defaultUser: GuestUserName.suggested(from: NSUserName()),
    hostBuild: ProcessInfo.processInfo.operatingSystemVersionString
)
let supervisor = VirtualMachineSupervisor(
    networks: networks,
    launcher: WorkspaceWorkerLauncher(workerApplication: workerApplication),
    library: library,
    processIdentifier: getpid(),
    version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
)

do {
    let listener = try DaemonListener(
        service: supervisor,
        coordinator: supervisor,
        networkObject: { networks.serialization(for: $0) }
    )
    logger.info("osmatesd is listening on \(DaemonContract.machServiceName, privacy: .public)")
    withExtendedLifetime(listener) {
        dispatchMain()
    }
} catch {
    logger.fault("osmatesd cannot listen: \(String(describing: error), privacy: .public)")
    exit(EXIT_FAILURE)
}

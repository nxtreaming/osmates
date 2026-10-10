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
// A build without the agents or Windows' display driver still makes machines; they just lack them (ADR-0016,
// ADR-0028, ADR-0030). GuestAgents.json names the agents (ADR-0040).
let resources = executable.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
var guestAgents: [GuestOperatingSystem: URL] = [:]
do {
    for entry in try GuestAgentPackages.manifest(in: resources).agents {
        let file = GuestAgentPackages.file(of: entry, in: resources)
        guard FileManager.default.fileExists(atPath: file.path) else {
            logger.error("The guest agent \(file.path, privacy: .public) is missing")
            continue
        }
        guestAgents[entry.system] = file
    }
} catch {
    logger.error("The guest agents are missing: \(String(describing: error), privacy: .public)")
}
let displayDriver: URL? = {
    let driver = resources.appending(path: "WindowsDrivers/\(WindowsDisplayDriver.folder)")
    guard FileManager.default.fileExists(atPath: driver.path) else {
        logger.error("Windows' display driver is missing from \(driver.path, privacy: .public)")
        return nil
    }
    return driver
}()

let networks = VmnetNetworkProvider()
let library = MachineLibrary(
    store: FileMachineStore(
        guestAgent: guestAgents[.linux], windowsGuestAgent: guestAgents[.windows],
        windowsDisplayDriver: displayDriver),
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
    processes: SystemProcessMonitor(),
    processIdentifier: getpid(),
    version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
)
let jobs = JobQueue(service: supervisor, output: FileJobOutputStore(), host: HostFiles())
Task { await supervisor.resume() }

do {
    let listener = try DaemonListener(
        service: supervisor,
        jobs: jobs,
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

// osmatesd: the per-user LaunchAgent; launchd starts it on the first message to its Mach service.

import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesContracts
import OSMatesDomain
import OSMatesImages
import OSMatesPlatform
import OSMatesStorage
import OSMatesVmnet
import OSMatesXPC
import Virtualization
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "daemon")

// A lookup of the newest restore image, in a process of its own (ADR-0068).
if CommandLine.arguments.dropFirst() == [RestoreImages.argument] {
    Task { exit(await RestoreImages.answerLatest()) }
    dispatchMain()
}

// The daemon runs from OSMates.app/Contents/Helpers, next to the worker app.
guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
    logger.fault("osmatesd cannot locate its own executable")
    exit(EXIT_FAILURE)
}
let workerApplication = executable.deletingLastPathComponent().appending(path: "OSMatesWorker.app")
// A build without the agents or Windows' drivers still makes machines; they just lack them (ADR-0016, ADR-0028,
// ADR-0030, ADR-0042, ADR-0043). GuestAgents.json names the agents (ADR-0040).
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
let windowsDrivers = resources.appending(path: "WindowsDrivers", directoryHint: .isDirectory)
for driver in WindowsDriver.all.map(\.folder) + [WindowsInstaller.winFsp.folder] {
    let folder = windowsDrivers.appending(path: driver)
    if !FileManager.default.fileExists(atPath: folder.path) {
        logger.error("The Windows driver \(folder.path, privacy: .public) is missing")
    }
}

// Virtualization.framework says what it allows; the engine has the Mac's processors and memory (ADR-0047).
let allowed = VZVirtualMachineConfiguration.self
let host = HostCapacity(
    processorCount: ProcessInfo.processInfo.processorCount, memorySize: ProcessInfo.processInfo.physicalMemory,
    virtualization: EngineLimits(
        cpuCounts: allowed.minimumAllowedCPUCount...allowed.maximumAllowedCPUCount,
        memorySizes: allowed.minimumAllowedMemorySize...allowed.maximumAllowedMemorySize))
let networks = VmnetNetworkProvider()
// ssh runs the CLI beside osmatesd as its ProxyCommand, with OSMates' file, which avoids the names the person's own
// configuration and this Mac use (ADR-0056).
let sshConfiguration = SSHConfigEditor.defaultIncludedFile
let store = FileMachineStore(
    sshConfiguration: sshConfiguration, guestAgent: guestAgents[.linux], windowsGuestAgent: guestAgents[.windows],
    windowsDrivers: windowsDrivers)
let library = MachineLibrary(
    store: store,
    images: ImageCache(),
    restoreImages: RestoreImages(executable: executable),
    secrets: KeychainSecretStore(),
    resolvers: SystemResolvers(),
    bundleLock: FileBundleLock(),
    host: host,
    defaultUser: GuestUserName.suggested(from: NSUserName()),
    sshCommand: executable.deletingLastPathComponent().appending(path: "osmates"),
    personSSH: SSHUserConfiguration(
        home: FileManager.default.homeDirectoryForCurrentUser, excluding: sshConfiguration),
    macName: LocalHostName.current(),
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
// Downloads an earlier osmatesd left go on by themselves; an installation goes on once its worker rejoins. What an
// earlier osmatesd left to delete goes first (ADR-0053).
Task {
    await store.reclaim()
    await supervisor.resume()
    await jobs.resumeCreations()
}
// ssh reads OSMates' file before its ProxyCommand asks osmatesd anything.
Task {
    do {
        try await library.writeSSHConfiguration()
    } catch {
        logger.error("OSMates' ssh configuration cannot be written: \(String(describing: error), privacy: .public)")
    }
}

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

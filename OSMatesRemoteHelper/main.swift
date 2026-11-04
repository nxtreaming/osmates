// osmates-remoted: MCP over HTTP on 127.0.0.1:7330 while Local is on; exits 0 when nothing is on (ADR-0150).

import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesRemote
import OSMatesVision
import OSMatesXPC
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

// One replaced before it started has nothing to serve: launchd starts the new build's (ADR-0093 point 1).
guard let executable = Bundle.main.executableURL else {
    logger.fault("osmates-remoted cannot locate its own executable")
    exit(EXIT_FAILURE)
}
guard let build = AppSignature.ownBuild(launchedFrom: AppSignature.launchPath(executable: executable)).build else {
    logger.notice("OSMates was replaced before osmates-remoted started")
    exit(EXIT_SUCCESS)
}

// launchd starts the helper for osmatesd's message on this service, which needs no other answer.
let wake: RemoteHelperWakeListener
do {
    wake = try RemoteHelperWakeListener()
} catch {
    logger.error("osmates-remoted takes no wake: \(String(describing: error), privacy: .public)")
    exit(EXIT_FAILURE)
}

let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
let daemon = XPCVirtualMachineService(connection: .remoteHelper(build: build.signature))
let activity = NetworkClientActivity()
let endpoint = MCPEndpoint(
    rules: .local, opener: XPCRemoteSessionOpener(build: build.signature, helper: daemon),
    activity: { activity.clientActed() },
    makeServer: MCPEndpoint.sessionServer(version: version, recognizer: VisionTextRecognizer()))
// The listener and the helper's life meet the MCP endpoint here (ADR-0004 rule 2).
let helper = RemoteHelper(daemon: daemon, endpoint: endpoint) {
    try await RemoteHTTPServer(host: LocalListener.host, port: Int(LocalListener.port), endpoint: endpoint)
}

// launchd's SIGTERM at a logout, an unregister or an update: the sessions go to osmatesd for the next helper.
let termination = TerminationSignal(bound: .seconds(15)) {
    await helper.drain()
}

Task {
    let ended = await helper.run()
    wake.cancel()
    exit(ended.status)
}

withExtendedLifetime((wake, termination)) {
    dispatchMain()
}

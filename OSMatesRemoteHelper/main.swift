// osmates-remoted: Local, This Network, the browser at the tailnet name, cloud clients at its Funnel name and osmatesd's
// dials; exits 0 when nothing is on (ADR-0150, ADR-0151, ADR-0174, ADR-0194).

import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesPlatform
import OSMatesRemote
import OSMatesVision
import OSMatesXPC
import SystemConfiguration
import os

let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

// One replaced before it started has nothing to serve: launchd starts the new build's (ADR-0093 point 1).
guard let executable = Bundle.main.executableURL else {
    logger.fault("osmates-remoted cannot locate its own executable")
    exit(EXIT_FAILURE)
}
let launchPath = AppSignature.launchPath(executable: executable)
guard let build = AppSignature.ownBuild(launchedFrom: launchPath).build else {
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

let daemon = XPCVirtualMachineService(connection: .remoteHelper(build: build.signature))
let activity = NetworkClientActivity()
let opener = XPCRemoteSessionOpener(build: build.signature, helper: daemon, cloud: daemon)
let makeServer = MCPEndpoint.sessionServer(
    version: Bundle.main.releaseVersion, recognizer: VisionTextRecognizer(),
    questionLinks: ApprovalLinkForm(associatedDomains: AppSignature.associatedDomains(ofApp: launchPath)))
let endpoint = MCPEndpoint(
    rules: .local, opener: opener, activity: { activity.clientActed() }, makeServer: makeServer)
// osmatesd keeps each paired Mac's session's lines as they change, so a helper that goes at once still hands it on.
let deviceSessions = DeviceMCPSessions(
    opener: opener, activity: { activity.clientActed() }, checkpoint: { try? await daemon.handOff([$0]) },
    makeServer: makeServer)

// The computer name macOS already announces on the network, which the other Mac shows.
let macName = DeviceName.own(
    SCDynamicStoreCopyComputerName(nil, nil) as String? ?? Host.current().localizedName ?? "Mac")
// One osmatesd pairs with itself when a Debug build is told so: its dials use a second identity and name
// (`defaults write com.osmates.OSMates.Remote OSMATES_REMOTE_TEST_OUTGOING_IDENTITY <label>`), compiled out of Release.
#if DEBUG
    let outgoingLabel =
        UserDefaults.standard.string(forKey: "OSMATES_REMOTE_TEST_OUTGOING_IDENTITY") ?? KeychainIdentities.label
    let outgoingName =
        UserDefaults.standard.string(forKey: "OSMATES_REMOTE_TEST_OUTGOING_NAME").map(DeviceName.own)
        ?? macName
#else
    let outgoingLabel = KeychainIdentities.label
    let outgoingName = macName
#endif

// The keychain's dialogs are off from here on: the helper never waits on one in the background.
let keychain = DeviceKeychain()

// Never made again in place of the key the paired Macs pin.
@Sendable func deviceIdentity(_ label: String, expected: DeviceFingerprint?) async throws -> DeviceIdentity {
    let own = label == KeychainIdentities.label
    let identity = try KeychainIdentities.device(label: label, expected: own ? expected : nil, keychain: keychain)
    if own, identity.fingerprint != expected {
        _ = try? await daemon.helperHello(RemoteHelperHello(fingerprint: identity.fingerprint))
    }
    return identity
}

// The person's ask, which waits on the keychain's dialog off Swift's threads.
@Sendable func deviceKey(_ request: DeviceKeyRequest, expected: DeviceFingerprint?) async -> DeviceKeyOutcome {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let identity =
                    switch request.action {
                    case .allow: try KeychainIdentities.allow(expected: expected, keychain: keychain)
                    case .renew: try KeychainIdentities.renew(keychain: keychain)
                    }
                continuation.resume(returning: .ready(identity.fingerprint))
            } catch let failure as DeviceKeyFailure {
                continuation.resume(returning: .refused(failure.problem))
            } catch {
                logger.error("The device key: \(String(describing: error), privacy: .public)")
                continuation.resume(returning: .refused(.unreadable))
            }
        }
    }
}

let trust = DeviceTrust()
let network = RemoteHelper.Network(
    service: daemon,
    listen: { state in
        let identity = try await deviceIdentity(KeychainIdentities.label, expected: state.thisMac)
        let host = DeviceHost(
            name: macName, spki: identity.spki, service: daemon, requests: daemon, sessions: deviceSessions,
            trust: trust, activity: { activity.clientActed() }, views: daemon, viewChannel: { ViewSocket($0) })
        return try await DeviceListener(security: .tls(identity), host: host, advertises: true, state: state)
    },
    dial: { dial, thisMac, answering in
        let identity: DeviceIdentity
        do {
            identity = try await deviceIdentity(outgoingLabel, expected: thisMac)
        } catch let failure as DeviceKeyFailure where outgoingLabel == KeychainIdentities.label {
            // osmatesd shows it with Allow… and New Device Key…, whether or not This Network is on.
            try? await daemon.dialed(dial.id, .keyRefused(failure.problem), socket: nil)
            return
        } catch {
            let reason = (error as? DeviceKeyFailure)?.problem.reason ?? String(describing: error)
            let refusal = DeviceRefusal(
                code: ServiceError.EncodedCase.remoteUnavailable.rawValue,
                message: "this Mac's device identity is unavailable: \(reason)")
            try? await daemon.dialed(dial.id, .failed(refusal), socket: nil)
            return
        }
        let dialer = DeviceDialer(security: .tls(identity))
        await DeviceDialing(
            name: outgoingName, spki: identity.spki, service: daemon, connect: dialer.connect,
            lines: { LineSocket($0, limit: $1) }, viewChannel: { ViewSocket($0) }
        ).dial(dial, answering: answering)
    },
    key: { request, thisMac in await deviceKey(request, expected: thisMac) },
    sessions: deviceSessions, nearby: BonjourNearbyMacs())

// Cloud clients reach MCP through the person's own Funnel, with TLS ending here under the tailnet's certificate; each
// name has one MCP endpoint, whose sessions a renewed certificate keeps.
let cloud = CloudService(
    funnel: TailscaleCommand(), service: daemon, macName: macName,
    makeMCP: { name in
        MCPEndpoint(rules: .cloud(name), opener: opener, activity: { activity.clientActed() }, makeServer: makeServer)
    },
    listen: { identity, endpoint in try await CloudWebListener(security: .tls(identity), endpoint: endpoint) })
let clientDocuments = URLSessionClientDocuments()

// The browser's sessions outlive a listener that reloads Tailscale's renewed certificate.
let webSessions = WebSessions()
let pushSigner = KeychainPushSigner(keychain: keychain)
let tailnet = TailnetService(
    source: TailscaleCommand(), service: daemon,
    endpoint: { name in
        WebEndpoint(
            site: name, macName: macName, requests: daemon, service: daemon, sessions: webSessions,
            signer: pushSigner, views: daemon, viewChannel: { ViewSocket($0) },
            authorizer: CloudAuthorizer(
                site: name, service: daemon, documents: clientDocuments, enabled: { await cloud.isOn }),
            activity: { activity.clientActed() })
    },
    listen: { found, identity, endpoint, machineNetworks in
        try await TailnetWebListener(
            security: .tls(identity), addresses: found.addresses, endpoint: endpoint, machineNetworks: machineNetworks)
    },
    sessions: webSessions,
    push: WebPushSender(macName: macName, requests: daemon, service: daemon, signer: pushSigner), cloud: cloud)

// The listeners and the helper's life meet the MCP endpoints here (ADR-0004 rule 2).
let helper = RemoteHelper(
    daemon: daemon, endpoint: endpoint,
    listen: { host in try await RemoteHTTPServer(host: host, port: Int(LocalListener.port), endpoint: endpoint) },
    network: network, tailnet: tailnet, cloud: cloud)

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

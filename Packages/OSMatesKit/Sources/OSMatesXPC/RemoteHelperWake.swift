import Foundation
import OSMatesApplication
import OSMatesContracts
import XPC
import os

// launchd starts the helper for a message on its own Mach service (ADR-0150 point 3).
public struct XPCRemoteHelperLauncher: RemoteHelperLauncher {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")
    static let wait = Duration.seconds(10)

    public init() {}

    public func wake() async {
        do {
            let session = try XPCSession(
                machService: UpdateBootstrap.remoteWakeService,
                requirement: PeerRequirements.process(signingIdentifier: UpdateBootstrap.remoteIdentifier))
            defer { session.cancel(reason: "The helper was woken.") }
            let woken = Task { try await session.bootstrap(XPCDictionary()) { _ in () } }
            let limit = Task {
                try await Task.sleep(for: Self.wait)
                woken.cancel()
            }
            defer { limit.cancel() }
            try await woken.value
        } catch {
            Self.logger.error("osmates-remoted could not be started: \(String(describing: error), privacy: .public)")
        }
    }
}

// The helper's side: any message from osmatesd's process is answered; being started was its point.
public final class RemoteHelperWakeListener: Sendable {
    private let listener: XPCListener

    public init() throws {
        listener = try XPCListener(
            service: UpdateBootstrap.remoteWakeService,
            requirement: PeerRequirements.process(signingIdentifier: DaemonContract.daemonIdentifier)
        ) { request in
            request.accept { (message: XPCDictionary) -> XPCDictionary? in
                message.reply(XPCDictionary())
                return nil
            }
        }
    }

    public func cancel() {
        listener.cancel()
    }
}

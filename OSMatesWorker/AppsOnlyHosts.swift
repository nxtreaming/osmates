import AppKit
import IOSurface
import OSMatesSeamlessHost
import OSMatesSeamlessWire

// A host of app windows as the worker reaches it: its own, in this process, or a launcher's session (ADR-0249 points
// 5 and 13).
@MainActor
protocol AppsOnlyHostSession: AnyObject {
    // The host's process, which another host yields the activation to.
    var process: Int32 { get }
    func send(_ message: WorkerMessage, surface: IOSurface?)
    // The session ends; a launcher quits.
    func end(reason: String?)
}

extension AppsOnlyHostSession {
    func send(_ message: WorkerMessage) {
        send(message, surface: nil)
    }
}

// The worker's own app windows, of apps without a launcher, under the machine's Dock tile: a host in this process on
// the direct transport, with no XPC between.
@MainActor
final class WorkerHostSession: AppsOnlyHostSession {
    private let transport: DirectSeamlessTransport
    private let host: SeamlessHost

    // `received` gets each message the host sends, the hello and its activation among them as it starts.
    init(build: String, machineName: String, received: @escaping @MainActor (HostMessage) -> Void) throws {
        transport = DirectSeamlessTransport(send: received)
        host = SeamlessHost(transport: transport, hello: SeamlessHost.Hello(build: build, app: nil, opened: false))
        transport.deliver(.welcome(machineName: machineName, appName: nil))
        try host.start()
    }

    var process: Int32 {
        ProcessInfo.processInfo.processIdentifier
    }

    // Whether one of its windows is key, which the clipboard follows (ADR-0045).
    var hasKeyWindow: Bool {
        host.hasKeyWindow
    }

    func send(_ message: WorkerMessage, surface: IOSurface?) {
        transport.deliver(message, surface: surface)
    }

    func end(reason: String?) {
        transport.end(reason: reason)
    }
}

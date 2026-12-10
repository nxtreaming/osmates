import AppKit
import IOSurface
import OSMatesDomain
import OSMatesPresentation
import OSMatesSeamlessWire
import Synchronization
import XPC

// The launchers' sessions (ADR-0249 point 13): an anonymous listener for each guest app, whose endpoint osmatesd hands
// that app's launcher once it checked the launcher's code. A session counts once its hello names this build and that
// app; a message out of the wire's bounds ends it.
@MainActor
final class AppsOnlyLaunchers {
    private let build: String
    private let machine: VirtualMachineID
    private let log: (String) -> Void
    private var listeners: [String: XPCListener] = [:]
    // Every session from its request to its end, said hello or not.
    private var live: [ObjectIdentifier: LauncherHostSession] = [:]
    var connected: (LauncherHostSession) -> Void = { _ in }
    var received: (HostMessage, LauncherHostSession) -> Void = { _, _ in }
    var disconnected: (LauncherHostSession) -> Void = { _ in }

    init(build: String, machine: VirtualMachineID, log: @escaping (String) -> Void) {
        self.build = build
        self.machine = machine
        self.log = log
    }

    // The same for as long as the view is on, so a launcher opened anew reaches it again.
    func endpoint(for app: String) -> XPCEndpoint {
        if let listener = listeners[app] { return listener.endpoint }
        let listener = XPCListener(targetQueue: .main) { [weak self] request in
            Self.accept(request, app: app, by: self)
        }
        listeners[app] = listener
        return listener.endpoint
    }

    // The view ended: no launcher reaches it any more.
    func stop() {
        for listener in listeners.values {
            listener.cancel()
        }
        listeners = [:]
        for session in live.values {
            session.cancel("The app windows ended.")
        }
        live = [:]
    }

    nonisolated private static func accept(
        _ request: XPCListener.IncomingSessionRequest, app: String, by launchers: AppsOnlyLaunchers?
    ) -> XPCListener.IncomingSessionRequest.Decision {
        let link = LauncherLink()
        let (decision, accepted) = request.accept(
            incomingMessageHandler: { [weak launchers] (dictionary: XPCDictionary) -> XPCDictionary? in
                let decoded = Result { () throws(WireError) in try HostMessage(dictionary) }
                let target = launchers
                onMain { target?.take(decoded, from: link) }
                return nil
            },
            cancellationHandler: { [weak launchers] _ in
                let target = launchers
                onMain { target?.ended(link) }
            })
        link.keep(accepted)
        onMain {
            guard let launchers else { return link.cancel("The app windows ended.") }
            launchers.started(link, app: app)
        }
        return decision
    }

    private func started(_ link: LauncherLink, app: String) {
        live[ObjectIdentifier(link)] = LauncherHostSession(
            app: app, identifier: LauncherNaming.bundleIdentifier(machine: machine, app: app), link: link, log: log)
    }

    private func take(_ decoded: Result<HostMessage, WireError>, from link: LauncherLink) {
        guard let session = live[ObjectIdentifier(link)] else { return }
        let message: HostMessage
        switch decoded {
        case .success(let decoded):
            message = decoded
        case .failure(let error):
            log("A launcher's session ended: it sent a message out of bounds (\(error)).")
            return session.cancel("The launcher sent a message out of bounds.")
        }
        guard !session.greeted else { return received(message, session) }
        guard case .hello(let build, let app, _) = message else {
            log("A launcher's session ended: it spoke before its hello.")
            return session.cancel("A launcher says hello first.")
        }
        if let refusal = AppsOnlyState.helloRefusal(
            build: build, app: app, workerBuild: self.build, endpointApp: session.app)
        {
            log("A launcher's session ended: \(refusal).")
            return session.cancel("The worker takes \(refusal) from no one.")
        }
        session.greeted = true
        connected(session)
    }

    private func ended(_ link: LauncherLink) {
        guard let session = live.removeValue(forKey: ObjectIdentifier(link)) else { return }
        session.isOver = true
        if session.greeted {
            disconnected(session)
        }
    }

    // The listener's queue is the main queue, so its events come on the main thread; off it, they wait for it.
    nonisolated static func onMain(_ body: @escaping @Sendable @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }
}

// One launcher's session: its app's windows go there, and its process is the launcher's, which LaunchServices knows by
// the bundle identifier osmatesd gave it.
@MainActor
final class LauncherHostSession: AppsOnlyHostSession {
    let app: String
    private let identifier: String
    private let log: (String) -> Void
    private let link: LauncherLink
    fileprivate var greeted = false
    fileprivate var isOver = false

    // A launcher closes its side once it has `end`; one that does not is let go of after this.
    static let endWait = Duration.seconds(5)

    fileprivate init(app: String, identifier: String, link: LauncherLink, log: @escaping (String) -> Void) {
        self.app = app
        self.identifier = identifier
        self.link = link
        self.log = log
    }

    // The newest of the launcher's processes, as one opened anew may still see the old one going; 0 for none.
    var process: Int32 {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { !$0.isTerminated }
            .max { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }?
            .processIdentifier ?? 0
    }

    func send(_ message: WorkerMessage, surface: IOSurface?) {
        guard !isOver else { return }
        do {
            try link.send(message.encoded(surface: surface))
        } catch {
            log("A launcher's session did not take a message: \(error)")
        }
    }

    func end(reason: String?) {
        guard !isOver else { return }
        send(.end(reason: reason))
        isOver = true
        let link = link
        Task {
            try? await Task.sleep(for: Self.endWait)
            link.cancel("The app windows of this app ended.")
        }
    }

    fileprivate func cancel(_ reason: String) {
        isOver = true
        link.cancel(reason)
    }
}

// A launcher's XPC session, which its handlers reach off the main actor.
nonisolated final class LauncherLink: Sendable {
    private let session = Mutex<XPCSession?>(nil)

    func keep(_ accepted: XPCSession) {
        session.withLock { $0 = accepted }
    }

    func send(_ dictionary: XPCDictionary) throws {
        try session.withLock { $0 }?.send(message: dictionary)
    }

    func cancel(_ reason: String) {
        session.withLock { $0 }?.cancel(reason: reason)
    }
}

import AppKit
import AuthenticationServices
import OSMatesApplication
import OSMatesDomain
import Synchronization

// macOS hands the callback to this session alone, also when another app registers the scheme (ADR-0212).
@MainActor
public final class SystemWebAuthentication: NSObject, WebAuthentication, ASWebAuthenticationPresentationContextProviding
{
    // Held until the page ends; a cancelled task cancels it.
    @MainActor private final class Running {
        var session: ASWebAuthenticationSession?
    }

    override public init() {
        super.init()
    }

    public nonisolated func authenticate(at url: URL, callback: BrowserCallback) async throws -> URL {
        try await start(url, Self.sessionCallback(callback))
    }

    // An https callback needs the app's associated domain for the host, under webcredentials.
    nonisolated static func sessionCallback(_ callback: BrowserCallback) -> ASWebAuthenticationSession.Callback {
        switch callback {
        case .customScheme(let scheme): .customScheme(scheme)
        case .https(let host, let path): .https(host: host, path: path)
        }
    }

    private func start(_ url: URL, _ callback: ASWebAuthenticationSession.Callback) async throws -> URL {
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                let finished = Mutex(false)
                let finish: @Sendable (Result<URL, any Error>) -> Void = { result in
                    let first = finished.withLock { done in
                        defer { done = true }
                        return !done
                    }
                    if first {
                        continuation.resume(with: result)
                    }
                }
                // Not the main actor's: the framework may call it on another queue.
                let session = ASWebAuthenticationSession(url: url, callback: callback) {
                    @Sendable answer, error in
                    if let answer {
                        finish(.success(answer))
                    } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        finish(.failure(WebAuthenticationError.cancelled))
                    } else {
                        finish(.failure(WebAuthenticationError.failed(error?.localizedDescription ?? "no answer")))
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                running.session = session
                if Task.isCancelled {
                    session.cancel()
                    finish(.failure(WebAuthenticationError.cancelled))
                } else if !session.start() {
                    finish(.failure(WebAuthenticationError.failed("the browser's page did not open")))
                }
            }
        } onCancel: {
            Task { @MainActor in running.session?.cancel() }
        }
    }

    // The window the person clicked in, else a new one, which the framework centres its sheet on.
    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? ASPresentationAnchor()
    }
}

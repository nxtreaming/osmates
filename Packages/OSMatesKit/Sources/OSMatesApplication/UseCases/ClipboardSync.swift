import Foundation
import OSMatesDomain

// What a machine's worker has of the Mac for the clipboard (ADR-0045).
public struct ClipboardHost: Sendable {
    public var pasteboard: any HostPasteboard
    public var files: any HostFileSystem
    // Where the guest's files are copied to on the Mac, such as $TMPDIR/OSMates Clipboard/<machine id>.
    public var folder: String

    public init(pasteboard: any HostPasteboard, files: any HostFileSystem, folder: String) {
        self.pasteboard = pasteboard
        self.files = files
        self.folder = folder
    }
}

// The Mac's content crosses on the person's paste, the guest's changes while the window is key (ADR-0045).
public actor ClipboardSync {
    public typealias Guest = @Sendable () async throws -> AgentGuestClipboard
    // Within the paste's input turn, which the runner holds (ADR-0035).
    public typealias PressPaste = @Sendable () async throws -> Void
    // The machine's shares as the guest sees them now, whose files cross as their paths (ADR-0043).
    public typealias Shares = @Sendable (any GuestAgent) async -> SharePaths?

    public struct Timing: Sendable {
        // How long one watch of the guest's clipboard waits, and how long after a failure the next starts.
        public var watch: Duration
        public var retry: Duration

        public init(watch: Duration = .seconds(10), retry: Duration = .seconds(1)) {
            self.watch = watch
            self.retry = retry
        }
    }

    private let host: ClipboardHost
    private let guest: Guest
    private let pressPaste: PressPaste
    private let shares: Shares
    private let timing: Timing

    private var sharing: ClipboardSharing
    private var isKey = false
    private var agentIsReady = false
    private var user: String?
    private var isLocked = false
    // Why the machine holds its guest, while it does: nothing new is asked of the guest meanwhile (ADR-0046).
    private var pauseReason: String?
    // An agent's lease is active and not paused: what it copies in the guest must not reach the Mac (ADR-0077).
    private var agentDrives = false
    // An answer of the agent that holds until the setting or the agent changes, or a failure until the next carry.
    private var problem: ClipboardChannel?
    private var copying: (direction: ClipboardDirection, fraction: Double?)?
    private var lastCarry: ClipboardTransfer?
    private var watcher: Task<Void, Never>?
    private var fileCopy: Task<Void, Never>?
    // The digests of the parts last carried to the Mac.
    private var carriedToMac: [ClipboardPart: String] = [:]
    // Files the guest copied while the window was key, which cross once it is not.
    private var pendingFiles: GuestClipboardState?
    // What the guest's clipboard got from the Mac, and what the Mac got from the guest: a change count and a sequence.
    private var pastedFromMac: (changeCount: Int, sequence: UInt64)?
    private var wroteToMac: (changeCount: Int, sequence: UInt64)?
    private var listeners: [UUID: AsyncStream<ClipboardStatus>.Continuation] = [:]

    public init(
        sharing: ClipboardSharing, host: ClipboardHost, guest: @escaping Guest, pressPaste: @escaping PressPaste,
        shares: @escaping Shares = { _ in nil }, timing: Timing = Timing()
    ) {
        self.sharing = sharing
        self.host = host
        self.guest = guest
        self.pressPaste = pressPaste
        self.shares = shares
        self.timing = timing
    }

    public var status: ClipboardStatus {
        ClipboardStatus(sharing: sharing, channel: channel, lastCarry: lastCarry)
    }

    private var channel: ClipboardChannel {
        if sharing == .off { return .off }
        if let pauseReason { return .unavailable("the machine is paused: \(pauseReason)") }
        if let copying { return .copying(copying.direction, fraction: copying.fraction) }
        if let problem { return problem }
        guard agentIsReady else { return .connecting }
        guard let user else { return .waitingForSignIn }
        return isLocked ? .locked(user: user) : .ready(user: user)
    }

    public func updates() -> AsyncStream<ClipboardStatus> {
        let (stream, continuation) = AsyncStream<ClipboardStatus>.makeStream()
        let listener = UUID()
        listeners[listener] = continuation
        continuation.onTermination = { _ in Task { await self.forget(listener) } }
        continuation.yield(status)
        return stream
    }

    private func forget(_ listener: UUID) {
        listeners[listener] = nil
    }

    private func publish() {
        let current = status
        for listener in listeners.values {
            listener.yield(current)
        }
    }

    // The Mac's copies of the guest's files from before are gone at the machine's start.
    public func start() {
        for name in (try? host.files.contents(of: host.folder)) ?? [] {
            try? host.files.remove(URL(filePath: host.folder).appending(path: name).path)
        }
    }

    public func apply(_ sharing: ClipboardSharing) {
        self.sharing = sharing
        problem = nil
        if !sharing.carriesToMac {
            pendingFiles = nil
            fileCopy?.cancel()
            fileCopy = nil
        }
        followWindow()
        publish()
    }

    // What the worker's heartbeat sees of the agent and the user at the screen.
    public func observe(agentIsReady: Bool, user: String?, isLocked: Bool = false) {
        let changed = agentIsReady != self.agentIsReady || user != self.user || isLocked != self.isLocked
        guard changed else { return }
        self.agentIsReady = agentIsReady
        self.user = user
        self.isLocked = isLocked
        problem = nil
        followWindow()
        publish()
    }

    // Nil once the guest runs again. A copy already under way goes on after the pause, and files the guest copied
    // before it cross once it is over.
    public func observePause(_ reason: String?) {
        guard reason != pauseReason else { return }
        pauseReason = reason
        followWindow()
        publish()
        if reason == nil, !isKey {
            copyPendingFiles()
        }
    }

    // Files the guest copied meanwhile cross once the person has the machine again.
    public func observeAgent(drives: Bool) {
        guard drives != agentDrives else { return }
        agentDrives = drives
        followWindow()
        if !drives, !isKey {
            copyPendingFiles()
        }
    }

    public func windowBecameKey() {
        isKey = true
        followWindow()
    }

    // Files the guest copied while the window was key cross now, since copying them takes a while.
    public func windowResignedKey() {
        isKey = false
        followWindow()
        copyPendingFiles()
    }

    private func copyPendingFiles() {
        guard sharing.carriesToMac, pauseReason == nil, !agentDrives, let files = pendingFiles else { return }
        pendingFiles = nil
        fileCopy?.cancel()
        fileCopy = Task { await copyFilesToMac(files) }
    }

    private func followWindow() {
        let watches =
            isKey && sharing.carriesToMac && agentIsReady && user != nil && !isLocked && pauseReason == nil
            && !agentDrives
        if watches, watcher == nil {
            watcher = Task { await watchGuest() }
        } else if !watches {
            watcher?.cancel()
            watcher = nil
        }
    }

    // MARK: - Mac to guest

    // The person pasted in the machine's window, whose paste action read the pasteboard.
    public func paste(_ pasted: PastedContent) async {
        guard sharing.carriesToGuest, pauseReason == nil else { return }
        do {
            let clipboard = try await guest()
            if try await guestStillHolds(pasted, on: clipboard) {
                try await pressPaste()
                return
            }
            var (content, fitted) = pasted.content.fitting(for: clipboard.system)
            var leftOut = pasted.leftOut + fitted
            var bytes = Self.bytes(of: content)
            let sequence: UInt64
            if let files = content.files, !files.isEmpty {
                do {
                    let put = try await ClipboardFiles(clipboard: clipboard, host: host.files).put(
                        files, shares: await shares(clipboard.agent), origin: .mac, concealed: pasted.isConcealed
                    ) { fraction in
                        await self.report(copying: .toGuest, fraction)
                    }
                    content.files = put.copy.paths
                    bytes = put.copy.bytes
                    sequence = put.sequence
                } catch ServiceError.clipboardLeftOut(let reason) {
                    content.files = nil
                    leftOut.append(ClipboardLeftOut(.files, reason))
                    sequence = try await clipboard.set(content, origin: .mac, concealed: pasted.isConcealed)
                }
            } else {
                sequence = try await clipboard.set(content, origin: .mac, concealed: pasted.isConcealed)
            }
            pastedFromMac = (pasted.changeCount, sequence)
            copying = nil
            problem = nil
            lastCarry = ClipboardTransfer(direction: .toGuest, parts: content.parts, bytes: bytes, leftOut: leftOut)
            publish()
            // An emptied clipboard pastes nothing.
            if !content.isEmpty {
                try await pressPaste()
            }
        } catch {
            fail(error)
        }
    }

    // The pasteboard is as it was when the guest got its content from it, or when it got the guest's, and the guest's
    // clipboard still holds that content.
    private func guestStillHolds(_ pasted: PastedContent, on clipboard: AgentGuestClipboard) async throws -> Bool {
        let carried: [(changeCount: Int, sequence: UInt64, origin: ClipboardOrigin)] = [
            pastedFromMac.map { ($0.changeCount, $0.sequence, .mac) },
            wroteToMac.map { ($0.changeCount, $0.sequence, .guest) },
        ].compactMap(\.self)
        for carry in carried where carry.changeCount == pasted.changeCount {
            let state = try await clipboard.state()
            if state.sequence == carry.sequence, state.origin == carry.origin { return true }
        }
        return false
    }

    // MARK: - Guest to Mac

    // What the guest holds when the window becomes key is no change made while it is key, so it does not cross.
    private func watchGuest() async {
        var after: UInt64?
        while !Task.isCancelled {
            do {
                let clipboard = try await guest()
                let state = try await clipboard.watch(after: after, waiting: after == nil ? .zero : timing.watch)
                guard !Task.isCancelled else { return }
                if after != nil, state.sequence != after {
                    try await carry(state, from: clipboard)
                }
                after = state.sequence
                if case .failed = problem {
                    problem = nil
                    publish()
                }
            } catch is CancellationError {
                return
            } catch ServiceError.guestFeatureUnavailable(let reason) {
                problem = .unavailable(reason)
                publish()
                return
            } catch {
                if Task.isCancelled { return }
                fail(error)
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    private func carry(_ state: GuestClipboardState, from clipboard: AgentGuestClipboard) async throws {
        guard state.origin == .guest else { return }
        let (parts, leftOut) = state.fitting(for: clipboard.system)
        pendingFiles = nil
        guard !parts.isEmpty else {
            if !leftOut.isEmpty { await emptyMac(leftOut: leftOut) }
            return
        }
        let digests = Dictionary(
            uniqueKeysWithValues: parts.compactMap { part in state.digest(of: part).map { (part, $0) } })
        guard await !macStillHolds(digests) else { return }
        if parts.contains(.files) {
            pendingFiles = state
            return
        }
        var content = ClipboardContent()
        for part in parts {
            let read = try await clipboard.read(part, of: state)
            content.text = read.text ?? content.text
            content.image = read.image ?? content.image
        }
        let changeCount = await host.pasteboard.write(content, concealed: state.isConcealed)
        carriedToMac = digests
        wroteToMac = (changeCount, state.sequence)
        lastCarry = ClipboardTransfer(
            direction: .toMac, parts: parts, bytes: Self.bytes(of: content), leftOut: leftOut)
        publish()
    }

    // A program in the guest that renders what it copied repeats it; one that copies it again after the person copied
    // on the Mac does not.
    private func macStillHolds(_ digests: [ClipboardPart: String]) async -> Bool {
        guard digests == carriedToMac, let wroteToMac else { return false }
        return await host.pasteboard.changeCount == wroteToMac.changeCount
    }

    private func emptyMac(leftOut: [ClipboardLeftOut]) async {
        _ = await host.pasteboard.clear()
        noteEmptied(leftOut: leftOut)
    }

    private func noteEmptied(leftOut: [ClipboardLeftOut]) {
        carriedToMac = [:]
        lastCarry = ClipboardTransfer(direction: .toMac, parts: [], bytes: 0, leftOut: leftOut)
        publish()
    }

    // Into a new folder, after the copies of before are deleted; the Mac's pasteboard is empty while the files copy.
    private func copyFilesToMac(_ state: GuestClipboardState) async {
        let folder = URL(filePath: host.folder).appending(path: ClipboardFiles.folderName()).path
        do {
            let clipboard = try await guest()
            let current = try await clipboard.state()
            guard current.sequence == state.sequence else { return }
            start()
            report(copying: .toMac, 0)
            let cleared = await host.pasteboard.clear()
            let copy = try await ClipboardFiles(clipboard: clipboard, host: host.files).copyToMac(
                current, into: folder, shares: await shares(clipboard.agent)
            ) { fraction in
                await self.report(copying: .toMac, fraction)
            }
            // The person may have copied on the Mac, or stopped the sharing, while the files copied.
            try Task.checkCancellation()
            guard sharing.carriesToMac, await host.pasteboard.changeCount == cleared else {
                throw CancellationError()
            }
            let changeCount = await host.pasteboard.write(
                ClipboardContent(files: copy.paths), concealed: current.isConcealed)
            carriedToMac = current.files?.digest.map { [.files: $0] } ?? [:]
            wroteToMac = (changeCount, current.sequence)
            copying = nil
            problem = nil
            lastCarry = ClipboardTransfer(direction: .toMac, parts: [.files], bytes: copy.bytes)
            publish()
        } catch ServiceError.clipboardLeftOut(let reason) {
            try? host.files.remove(folder)
            copying = nil
            noteEmptied(leftOut: [ClipboardLeftOut(.files, reason)])
        } catch {
            try? host.files.remove(folder)
            fail(Task.isCancelled ? CancellationError() : error)
        }
    }

    // MARK: - State

    private func report(copying direction: ClipboardDirection, _ fraction: Double?) {
        copying = (direction, fraction)
        publish()
    }

    private func fail(_ error: any Error) {
        copying = nil
        switch error {
        case ServiceError.guestNotSignedIn:
            user = nil
            followWindow()
        case ServiceError.guestScreenLocked(_, let user, _):
            self.user = user
            isLocked = true
            followWindow()
        case ServiceError.guestFeatureUnavailable(let reason):
            problem = .unavailable(reason)
        case is CancellationError:
            break
        default:
            problem = .failed(String(describing: error))
        }
        publish()
    }

    private static func bytes(of content: ClipboardContent) -> UInt64 {
        UInt64((content.text?.utf8.count ?? 0) + (content.image?.png.count ?? 0))
    }
}

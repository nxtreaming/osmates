import Foundation
import OSMatesApplication
import OSMatesDomain

// Lines are copied unread; the helper checks them (ADR-0151 point 6).
public struct RemoteMCPRelay: Sendable {
    // The session to take back, or nil for a new one; the host's session id comes back with the lines.
    public typealias Connect =
        @Sendable (RemoteSessionID?) async throws -> (
            session: RemoteSessionID?, channel: any LineChannel
        )

    public var connect: Connect
    public var resumeWithin: Duration
    public var retry: Duration

    public init(connect: @escaping Connect, resumeWithin: Duration = .seconds(120), retry: Duration = .seconds(2)) {
        self.connect = connect
        self.resumeWithin = resumeWithin
        self.retry = retry
    }

    // Returns once the agent's input ended and the session's last answers came, or throws why the Mac refused.
    public func run(input: AsyncStream<Data>, output: @escaping @Sendable (Data) -> Void) async throws {
        let outlet = Outlet()
        let pumping = Task {
            for await line in input {
                while true {
                    let channel = await outlet.current()
                    if await channel.send(line) { break }
                    await outlet.lost(channel)
                }
            }
            await outlet.inputEnded()
        }
        defer { pumping.cancel() }
        var session: RemoteSessionID?
        var cutAt: ContinuousClock.Instant?
        while true {
            let channel: any LineChannel
            do {
                let connected = try await connect(session)
                session = connected.session ?? session
                channel = connected.channel
                cutAt = nil
            } catch ServiceError.remoteUnavailable(let reason) {
                // Within 2 minutes of a cut the host keeps the session; a Mac that refused it does not.
                guard let since = cutAt, ContinuousClock.now - since < resumeWithin else {
                    throw ServiceError.remoteUnavailable(reason)
                }
                try await Task.sleep(for: retry)
                continue
            }
            await outlet.set(channel)
            for await line in channel.lines {
                output(line)
            }
            await outlet.lost(channel)
            channel.close()
            if await outlet.hasInputEnded { return }
            cutAt = cutAt ?? .now
        }
    }

    // The channel the agent's lines go to now, which a cut replaces; a line not sent waits for the next.
    actor Outlet {
        private var channel: (any LineChannel)?
        private var waiting: [CheckedContinuation<any LineChannel, Never>] = []
        private var ended = false

        func set(_ channel: any LineChannel) {
            self.channel = channel
            if ended {
                channel.finishWriting()
            }
            for waiter in waiting {
                waiter.resume(returning: channel)
            }
            waiting = []
        }

        func current() async -> any LineChannel {
            if let channel { return channel }
            return await withCheckedContinuation { waiting.append($0) }
        }

        func lost(_ gone: any LineChannel) {
            if channel === gone {
                channel = nil
            }
        }

        // The agent closed its end: the session's last answers still come, then the connection ends.
        func inputEnded() {
            ended = true
            channel?.finishWriting()
        }

        var hasInputEnded: Bool { ended }
    }
}

import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// A view's messages between a WebSocket and the socket osmatesd handed over, the worker's or the app's, each parsed
// before it goes on (ADR-0174 point 1).
struct ViewRelay: Sendable {
    // The device's bytes unwritten to the worker past which the view closes.
    static let deviceBacklog = 64 * 1024

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    var activity: @Sendable () -> Void = {}

    // The host's side: the device's messages to the worker within 64 KiB, the worker's only while the WebSocket can
    // take them.
    func host(_ channel: any DeviceChannel, reader: StreamReader, worker: any ViewChannel) async {
        let writer = BoundedWriter(channel: worker, bound: Self.deviceBacklog)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while let frame = await reader.next() {
                    guard (try? ViewMessage.decode(frame, from: .toWorker)) != nil else {
                        await channel.send(binary: ViewMessage.ended(.malformed).encoded)
                        return
                    }
                    activity()
                    guard writer.put(frame) else {
                        Self.logger.notice("A view's device sent more than the worker took; the view closes")
                        return
                    }
                }
            }
            group.addTask {
                for await message in worker.messages {
                    guard (try? ViewMessage.decode(message, from: .toViewer)) != nil else { return }
                    await channel.waitUntilWritable()
                    await channel.send(binary: message)
                }
            }
            // Either side's end closes both, which ends the other task's read.
            await group.next()
            group.cancelAll()
            worker.close()
            await channel.close(nil)
        }
    }

    // The viewing Mac's side: the host's messages to the app, the app's to the host, each whole before the next is
    // read, so a reader that stops makes the other side wait.
    func dialed(
        _ channel: any DeviceChannel, reader: StreamReader, app: any ViewChannel, end: @Sendable () async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while let frame = await reader.next() {
                    guard let message = try? ViewMessage.decode(frame, from: .toViewer),
                        await app.writeAll(message.encoded)
                    else { return }
                }
            }
            group.addTask {
                for await bytes in app.messages {
                    guard let message = try? ViewMessage.decode(bytes, from: .toWorker) else { return }
                    activity()
                    await channel.waitUntilWritable()
                    await channel.send(binary: message.encoded)
                }
            }
            await group.next()
            group.cancelAll()
            app.close()
            await end()
        }
    }
}

// Writes without waiting and keeps what the socket didn't take, refusing past `bound` bytes kept.
final class BoundedWriter: Sendable {
    private let channel: any ViewChannel
    private let bound: Int
    private let state = Mutex((pending: Data(), waits: false, failed: false))

    init(channel: any ViewChannel, bound: Int) {
        self.channel = channel
        self.bound = bound
    }

    func put(_ bytes: Data) -> Bool {
        let fits = state.withLock { state -> Bool in
            guard !state.failed, state.pending.count + bytes.count <= bound else { return false }
            state.pending.append(bytes)
            return true
        }
        guard fits else { return false }
        flush()
        return !state.withLock { $0.failed }
    }

    var pending: Int { state.withLock { $0.pending.count } }

    private func flush() {
        state.withLock { state in
            guard !state.waits, !state.failed, !state.pending.isEmpty else { return }
            guard let written = channel.write(state.pending) else {
                state.failed = true
                return
            }
            state.pending = Data(state.pending.dropFirst(written))
            guard !state.pending.isEmpty else { return }
            state.waits = true
            channel.whenWritable { [weak self] in
                self?.state.withLock { $0.waits = false }
                self?.flush()
            }
        }
    }
}

extension ViewChannel {
    // Every byte, waiting for room as it needs; false once the other end went.
    func writeAll(_ bytes: Data) async -> Bool {
        var offset = 0
        while offset < bytes.count {
            guard let written = write(bytes.dropFirst(offset)) else { return false }
            offset += written
            if offset < bytes.count {
                await withCheckedContinuation { continuation in whenWritable { continuation.resume() } }
            }
        }
        return true
    }
}

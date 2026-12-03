import Foundation
import OSMatesDomain
import Synchronization

// The trail's machines file by file, so `auditMachines` reads no file again: the writer adds each record it writes, a
// file it closed never changes and is saved, and a file without a summary, as at the first start or after a crash, is
// read once, at the trail's open or at the first request, one read at a time (ADR-0098 point 10).
public final class AuditMachineIndex: Sendable {
    private struct State {
        var files: [String: AuditFileMachines] = [:]
        // The file the writer is writing.
        var live: String?
        // The saved summaries were taken, before any file is read for its own.
        var loaded = false
        var reading: Task<Void, any Error>?
    }

    private let store: any AuditStore
    private let saved: (any AuditIndexStore)?
    private let state = Mutex(State())

    public init(store: any AuditStore, saved: (any AuditIndexStore)? = nil) {
        self.store = store
        self.saved = saved
    }

    // MARK: - The writer's

    func begin(_ file: String) {
        state.withLock { state in
            state.files[file] = AuditFileMachines()
            state.live = file
        }
    }

    func add(_ record: AuditRecord, to file: String) {
        guard record.machine != nil else { return }
        state.withLock { $0.files[file]?.add(record) }
    }

    // The writer ended the file as it wrote it.
    func close(_ file: String, size: UInt64, lastHash: String) {
        let summary = state.withLock { state -> AuditFileMachines? in
            if state.live == file {
                state.live = nil
            }
            state.files[file]?.size = size
            state.files[file]?.lastHash = lastHash
            return state.files[file]
        }
        if let summary {
            try? saved?.save(summary, of: file)
        }
    }

    // A file moved away or written by another process is read as it is once asked.
    func discard(_ file: String) {
        state.withLock { state in
            if state.live == file {
                state.live = nil
            }
            state.files[file] = nil
        }
    }

    func remove(_ file: String) {
        state.withLock { $0.files[file] = nil }
        try? saved?.remove(file)
    }

    // At the trail's open: the files without a summary are read meanwhile, apart from any request.
    func prepare() {
        Task(priority: .utility) { try? await self.complete(skipping: nil) }
    }

    // MARK: - The reader's

    // The machines of `files`, in seq order. A file without a summary, as the snapshot's when no writer adds to this
    // index or the newest while none is live here, is read for this request alone: the snapshot's up to its length.
    func machines(in files: [String], upTo snapshot: AuditSnapshot) async throws -> [AuditedMachine] {
        let current = snapshot.file
        let isLive = state.withLock { state in current != nil && state.live == current }
        try await complete(skipping: isLive ? nil : current)
        var summaries = state.withLock { state in files.map { state.files[$0] } }
        for (index, name) in files.enumerated() where summaries[index] == nil {
            do {
                let data = try store.read(name, from: 0, upTo: name == current ? snapshot.length : nil)
                summaries[index] = AuditFileMachines(lines: data)
            } catch {
                // Retention removed it meanwhile.
                guard try store.fileNames().contains(name) else { continue }
                throw error
            }
        }
        return AuditFileMachines.machines(summaries.compactMap(\.self))
    }

    // Until a read that began after this call ended: one began earlier may have listed the files before a new one.
    private func complete(skipping current: String?) async throws {
        while true {
            let (reading, isOwn) = state.withLock { state -> (Task<Void, any Error>, Bool) in
                if let reading = state.reading {
                    return (reading, false)
                }
                let reading = Task.detached(priority: .utility) { [self] in
                    defer { self.state.withLock { $0.reading = nil } }
                    try read(skipping: current)
                }
                state.reading = reading
                return (reading, true)
            }
            try await reading.value
            if isOwn {
                return
            }
        }
    }

    // While no file is live here, as before the trail opens while an older osmatesd still writes, the newest file may
    // still grow, so it is not kept.
    private func read(skipping current: String?) throws {
        load()
        let names = AuditFile.ordered(try store.fileNames())
        for name in names where name != current {
            let isNewest = name == names.last
            guard state.withLock({ $0.files[name] == nil && $0.live != name && ($0.live != nil || !isNewest) }) else {
                continue
            }
            let data: Data
            do {
                data = try store.read(name, from: 0, upTo: nil)
            } catch {
                // Retention removed it meanwhile.
                guard try store.fileNames().contains(name) else { continue }
                throw error
            }
            let summary = AuditFileMachines(lines: data)
            let isNew = state.withLock { state in
                guard state.files[name] == nil, state.live != name else { return false }
                state.files[name] = summary
                return true
            }
            if isNew {
                try? saved?.save(summary, of: name)
            }
        }
    }

    // A saved summary whose file's length or last hash changed is read again; one whose file is gone is removed. While
    // the files cannot be listed, every file is read.
    private func load() {
        guard let saved, !state.withLock({ $0.loaded }), let listed = try? store.list() else { return }
        let summaries = (try? saved.summaries()) ?? [:]
        var kept: [String: AuditFileMachines] = [:]
        for file in listed {
            if let summary = summaries[file.name], summary.size == file.size, summary.lastHash == file.lastHash {
                kept[file.name] = summary
            }
        }
        state.withLock { state in
            for (name, summary) in kept where state.files[name] == nil && state.live != name {
                state.files[name] = summary
            }
            state.loaded = true
        }
        let names = Set(listed.map(\.name))
        for name in summaries.keys where !names.contains(name) {
            try? saved.remove(name)
        }
    }
}

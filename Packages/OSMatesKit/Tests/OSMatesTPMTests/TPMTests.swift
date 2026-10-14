import Foundation
import Synchronization
import Testing

@testable import OSMatesTPM

// libtpms runs one TPM in a process, so the tests take turns.
@Suite(.serialized, .timeLimit(.minutes(1))) final class TPMTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "osmates-tpm-\(UUID().uuidString)")
    var permanent: URL { directory.appending(path: "tpm2-00.permall") }

    // TPM2_Startup(TPM_SU_CLEAR), TPM2_GetRandom for 8 bytes, and TPM2_Shutdown(TPM_SU_CLEAR), which saves the state.
    static let startup = Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0])
    static let random = Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x7B, 0, 8])
    static let shutdown = Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x45, 0, 0])
    static let succeeded = Data([0x80, 0x01, 0, 0, 0, 10, 0, 0, 0, 0])

    deinit {
        chmod(directory.path, 0o755)
        try? FileManager.default.removeItem(at: directory)
    }

    // On a thread of its own, since a save that waits holds the command.
    static func execute(_ command: Data, on tpm: TPM) async -> Data {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: tpm.execute(command, locality: 0)) }
        }
    }

    // A TPM that ran and saved its state, released.
    func makeState() throws {
        let tpm = try TPM(state: directory)
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
    }

    @Test func startsAnswersAndKeepsItsState() throws {
        let tpm = try TPM(state: directory)
        #expect(tpm.bufferSize == 4096)
        #expect(throws: TPMError.alreadyRunning) { try TPM(state: directory) }

        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
        let random = tpm.execute(Self.random, locality: 0)
        #expect(random.count == 20)
        #expect(random.prefix(12) == Data([0x80, 0x01, 0, 0, 0, 20, 0, 0, 0, 0, 0, 8]))

        let file = try Data(contentsOf: permanent)
        #expect(file.prefix(6) == Data("OSMTPM".utf8))
        #expect(try TPMStateFile.decode(file).count > 1000)
        let mode = try FileManager.default.attributesOfItem(atPath: permanent.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["tpm2-00.permall"])
    }

    @Test func refusesADamagedState() throws {
        try makeState()
        var file = try Data(contentsOf: permanent)
        file[file.count - 100] ^= 0x01
        try file.write(to: permanent)

        let error = #expect(throws: TPMError.self) { try TPM(state: directory) }
        guard case .damagedState(let path, _)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(path == permanent.path)
        let description = error?.description ?? ""
        #expect(description.contains("The TPM's state in \(permanent.path) is damaged"))
        #expect(description.contains("SHA-256"))
        #expect(description.contains("Revert the machine to a snapshot"))
        #expect(description.contains("move \(directory.path) out of its bundle"))
    }

    // _TPM_Init at a platform reset checks the state as the start does (ADR-0051).
    @Test func refusesADamagedStateAtAReset() throws {
        let tpm = try TPM(state: directory)
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
        var file = try Data(contentsOf: permanent)
        file[file.count - 100] ^= 0x01
        try file.write(to: permanent)

        let error = #expect(throws: TPMError.self) { try tpm.restart() }
        guard case .damagedState(let path, let reason)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(path == permanent.path)
        #expect(reason.contains("SHA-256"), "\(reason)")
    }

    // A new TPM saves its state while libtpms starts; once that fails, a later TPM in the process still starts.
    @Test func failsToStartWhenItCannotSaveANewState() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(chmod(directory.path, 0o555) == 0)

        #expect(throws: TPMError.unsaved(file: permanent.path, reason: String(cString: strerror(EACCES)))) {
            try TPM(state: directory)
        }
        #expect(!FileManager.default.fileExists(atPath: permanent.path))

        #expect(chmod(directory.path, 0o755) == 0)
        let tpm = try TPM(state: directory)
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
    }

    @Test func refusesAStateItCannotRead() throws {
        try makeState()
        #expect(chmod(permanent.path, 0) == 0)

        #expect(throws: TPMError.unreadable(file: permanent.path, reason: String(cString: strerror(EACCES)))) {
            try TPM(state: directory)
        }
    }

    @Test func refusesAStateLibtpmsCannotLoad() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try TPMStateFile.encode(Data((0..<64).map { _ in UInt8.random(in: 0...255) })).write(to: permanent)

        let error = #expect(throws: TPMError.self) { try TPM(state: directory) }
        guard case .damagedState(_, let reason)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(reason.contains("libtpms cannot load it"))
    }

    // What a crash left of a save goes, and the TPM starts from the state saved before it.
    @Test func removesAnUnfinishedSave() throws {
        try makeState()
        let saved = try Data(contentsOf: permanent)
        let unfinished = directory.appending(path: "tpm2-00.permall.new")
        try Data("half".utf8).write(to: unfinished)

        let tpm = try TPM(state: directory)
        #expect(!FileManager.default.fileExists(atPath: unfinished.path))
        #expect(try Data(contentsOf: permanent) == saved)
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
    }

    // A save that fails holds its command and says so once, and once more when it went through (ADR-0051).
    @Test func holdsWhileTheStateCannotBeSaved() async throws {
        let reports = Mutex<[TPM.SaveFailure?]>([])
        let tpm = try TPM(state: directory, retryInterval: .milliseconds(20)) { failure in
            reports.withLock { $0.append(failure) }
        }
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
        #expect(chmod(directory.path, 0o555) == 0)

        let response = Task { await Self.execute(Self.shutdown, on: tpm) }
        try await eventually { reports.withLock { !$0.isEmpty } }
        try await Task.sleep(for: .milliseconds(200))
        let failure = try #require(reports.withLock { $0.first } ?? nil)
        #expect(failure.path == permanent.path)
        #expect(failure.code == EACCES && !failure.isVolumeFull)
        #expect(reports.withLock { $0.count } == 1, "said once, however often it tries")

        #expect(chmod(directory.path, 0o755) == 0)
        #expect(await response.value == Self.succeeded)
        #expect(reports.withLock { $0.count } == 2)
        #expect(reports.withLock { $0.last } == .some(nil))
        #expect(try TPMStateFile.decode(Data(contentsOf: permanent)).count > 1000)
    }

    @Test func stopsWaitingWhenStopped() async throws {
        let reports = Mutex(0)
        let tpm = try TPM(state: directory, retryInterval: .seconds(30)) { _ in reports.withLock { $0 += 1 } }
        #expect(tpm.execute(Self.startup, locality: 0) == Self.succeeded)
        let saved = try Data(contentsOf: permanent)
        #expect(chmod(directory.path, 0o555) == 0)

        let response = Task { await Self.execute(Self.shutdown, on: tpm) }
        try await eventually { reports.withLock { $0 } == 1 }
        let stopped = ContinuousClock.now
        tpm.stop()
        #expect(await response.value != Self.succeeded)
        #expect(ContinuousClock.now - stopped < .milliseconds(200))
        #expect(try Data(contentsOf: permanent) == saved, "the last state saved stays")
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }
}

import CLibTPMS
import Darwin
import Foundation
import Synchronization

// A TPM 2.0 from libtpms, one in a process as libtpms allows, with swtpm's file names (ADR-0022, ADR-0051).
public final class TPM: Sendable {
    public struct SaveFailure: Hashable, Sendable {
        public var path: String
        public var code: Int32

        public var isVolumeFull: Bool { code == ENOSPC || code == EDQUOT }
        public var reason: String { String(cString: strerror(code)) }
    }

    // `response` is guarded by `commands`.
    private let commands = Mutex<Response>(Response())
    private let directory: URL
    public let bufferSize: Int

    private struct Response: @unchecked Sendable {
        // libtpms grows this buffer as responses need and reuses it.
        var buffer: UnsafeMutablePointer<UInt8>?
        var capacity: UInt32 = 0
    }

    // libtpms' TPM_BUFFER_MAX.
    public static let defaultBufferSize = 4096

    // `stalled` hears the first failed save of a state, and nil once it went through after failing. A restored
    // machine's TPM starts with the volatile state its `volatileState()` gave, beside the permanent state in
    // `directory` (ADR-0064). `bufferSize` is the largest command and response, which the interface carries.
    public init(
        state directory: URL, bufferSize: Int = TPM.defaultBufferSize, restoring volatile: Data? = nil,
        retryInterval: Duration = .seconds(2), stalled: @escaping @Sendable (SaveFailure?) -> Void = { _ in }
    ) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try storage.withLock { storage in
            guard storage.directory == nil else { throw TPMError.alreadyRunning }
            storage = Storage(directory: directory, retryInterval: retryInterval, stalled: stalled)
        }
        do {
            try Self.removeUnfinishedSaves(in: directory)
            try Self.check(TPMLIB_ChooseTPMVersion(TPMLIB_TPM_VERSION_2), "TPMLIB_ChooseTPMVersion")
            var callbacks = Self.callbacks
            try Self.check(TPMLIB_RegisterCallbacks(&callbacks), "TPMLIB_RegisterCallbacks")
            try Self.start(in: directory, bufferSize: bufferSize, restoring: volatile)
        } catch {
            storage.withLock { $0 = Storage() }
            throw error
        }
        // A save that fails from now on holds the machine instead of failing the command.
        storage.withLock { $0.retries = true }
        self.bufferSize = Int(TPMLIB_SetBufferSize(0, nil, nil))
    }

    deinit {
        TPMLIB_Terminate()
        commands.withLock { response in
            if let buffer = response.buffer { TPM_Free(buffer) }
        }
        storage.withLock { $0 = Storage() }
    }

    // Runs one command from `locality` and returns the response, which holds the TPM's own error codes.
    public func execute(_ command: Data, locality: UInt8) -> Data {
        commands.withLock { response in
            storage.withLock { $0.locality = locality }
            var input = [UInt8](command)
            var size: UInt32 = 0
            let result = TPMLIB_Process(&response.buffer, &size, &response.capacity, &input, UInt32(input.count))
            guard result == Self.success, let buffer = response.buffer else { return Self.failureResponse }
            return Data(bytes: buffer, count: Int(size))
        }
    }

    // _TPM_Init at a platform reset: libtpms drops its volatile state and loads the NV state, checked again.
    public func restart() throws {
        try commands.withLock { _ in
            TPMLIB_Terminate()
            try Self.start(in: directory, bufferSize: bufferSize)
        }
    }

    // The running TPM's volatile state: its sessions, loaded objects and PCRs, between commands (TPMLIB_GetState).
    public func volatileState() throws -> Data {
        try commands.withLock { _ in
            var buffer: UnsafeMutablePointer<UInt8>?
            var length: UInt32 = 0
            try Self.check(TPMLIB_GetState(TPMLIB_STATE_VOLATILE, &buffer, &length), "TPMLIB_GetState")
            guard let buffer else { throw TPMError.failed("TPMLIB_GetState", 0) }
            defer { TPM_Free(buffer) }
            return Data(bytes: buffer, count: Int(length))
        }
    }

    // Asks a running command to stop early; libtpms checks for this during long ones such as key generation.
    public func cancel() {
        _ = TPMLIB_CancelCommand()
    }

    // Ends a save that waits to be tried again, which fails its command; the files keep the last state saved.
    public func stop() {
        storage.withLock { $0.isStopping = true }
    }

    // A state that libtpms cannot take stops here, before it would start a TPM in failure mode. libtpms hands a volatile
    // state set before TPMLIB_MainInit to that one _TPM_Init, so a later restart starts from the NV state alone.
    private static func start(in directory: URL, bufferSize: Int, restoring volatile: Data? = nil) throws {
        let permanent = file(TPM_PERMANENT_ALL_NAME, in: directory)
        if let contents = try read(permanent) {
            do throws(TPMStateFile.Problem) {
                _ = try TPMStateFile.decode(contents)
            } catch {
                throw TPMError.damagedState(file: permanent.path, reason: error.reason)
            }
            let result = TPMLIB_ValidateState(TPMLIB_STATE_PERMANENT, 0)
            guard result == success else {
                throw TPMError.damagedState(
                    file: permanent.path, reason: "libtpms cannot load it (result 0x\(String(result, radix: 16)))")
            }
        } else {
            // A new TPM gets every command and algorithm of libtpms 0.10; one with state keeps the profile it has.
            try check(TPMLIB_SetProfile(#"{"Name":"default-v1"}"#), "TPMLIB_SetProfile")
        }
        if let volatile {
            let result = volatile.withUnsafeBytes { bytes in
                TPMLIB_SetState(
                    TPMLIB_STATE_VOLATILE, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count))
            }
            try check(result, "TPMLIB_SetState")
        }
        // Process-wide in libtpms, so each start sets it; libtpms advertises it as TPM_PT_MAX_COMMAND_SIZE.
        _ = TPMLIB_SetBufferSize(UInt32(bufferSize), nil, nil)
        storage.withLock { $0.unsaved = nil }
        let result = TPMLIB_MainInit()
        let unsaved = storage.withLock { $0.unsaved }
        guard unsaved == nil, result == success else {
            // MainInit locks libtpms to TPM 2.0 until Terminate, which the next TPM in this process needs undone.
            TPMLIB_Terminate()
            if let unsaved { throw TPMError.unsaved(file: unsaved.path, reason: unsaved.reason) }
            throw TPMError.failed("TPMLIB_MainInit", result)
        }
    }

    // Nil when there is no such file; at most one byte more than a state can take.
    private static func read(_ file: URL) throws -> Data? {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            guard errno == ENOENT else {
                throw TPMError.unreadable(file: file.path, reason: String(cString: strerror(errno)))
            }
            return nil
        }
        defer { close(descriptor) }
        var contents = Data(count: TPMStateFile.maximumSize + 1)
        var count = 0
        while count < contents.count {
            let result = contents.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress?.advanced(by: count), $0.count - count)
            }
            if result == 0 { break }
            if result < 0 {
                if errno == EINTR { continue }
                throw TPMError.unreadable(file: file.path, reason: String(cString: strerror(errno)))
            }
            count += result
        }
        return contents.prefix(count)
    }

    // What a crash left of a save that never reached its rename.
    private static func removeUnfinishedSaves(in directory: URL) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".new") {
            try FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    // MARK: - Callbacks

    private static let success: TPM_RESULT = 0
    private static let fail: TPM_RESULT = 9
    // TPM_RETRY tells libtpms that there is no such state yet.
    private static let retry: TPM_RESULT = 0x800

    // TPM_RC_FAILURE in a response header, for a command libtpms cannot process at all or a response an interface
    // cannot carry.
    public static let failureResponse = Data([0x80, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x01, 0x01])

    private static func file(_ name: String, in directory: URL) -> URL {
        directory.appending(path: "tpm2-00.\(name)")
    }

    private static func check(_ result: TPM_RESULT, _ call: String) throws {
        guard result == success else { throw TPMError.failed(call, result) }
    }

    private static let callbacks = libtpms_callbacks(
        sizeOfStruct: Int32(MemoryLayout<libtpms_callbacks>.size),
        tpm_nvram_init: { TPM.success },
        tpm_nvram_loaddata: { data, length, _, name in
            guard let data, let length, let name, let directory = storage.withLock({ $0.directory }) else {
                return TPM.fail
            }
            let contents: Data
            do {
                guard let read = try TPM.read(TPM.file(String(cString: name), in: directory)) else { return TPM.retry }
                contents = read
            } catch {
                return TPM.fail
            }
            guard let blob = try? TPMStateFile.decode(contents), TPM_Malloc(data, UInt32(blob.count)) == TPM.success,
                let buffer = data.pointee
            else { return TPM.fail }
            blob.copyBytes(to: buffer, count: blob.count)
            length.pointee = UInt32(blob.count)
            return TPM.success
        },
        tpm_nvram_storedata: { data, length, _, name in
            guard let data, let name, let directory = storage.withLock({ $0.directory }) else { return TPM.fail }
            let contents = TPMStateFile.encode(Data(bytes: data, count: Int(length)))
            return TPM.save(contents, to: TPM.file(String(cString: name), in: directory)) ? TPM.success : TPM.fail
        },
        tpm_nvram_deletename: { _, name, mustExist in
            guard let name, let directory = storage.withLock({ $0.directory }) else { return TPM.fail }
            let file = TPM.file(String(cString: name), in: directory)
            guard FileManager.default.fileExists(atPath: file.path) else {
                return mustExist != 0 ? TPM.fail : TPM.success
            }
            return (try? FileManager.default.removeItem(at: file)) == nil ? TPM.fail : TPM.success
        },
        tpm_io_init: { TPM.success },
        tpm_io_getlocality: { modifier, _ in
            modifier?.pointee = TPM_MODIFIER_INDICATOR(storage.withLock { $0.locality })
            return TPM.success
        },
        tpm_io_getphysicalpresence: { presence, _ in
            presence?.pointee = 0
            return TPM.success
        })

    // libtpms puts the TPM in failure mode when a save fails, so a running TPM waits and tries again instead.
    private static func save(_ contents: Data, to file: URL) -> Bool {
        var failure: SaveFailure?
        while true {
            let code = write(contents, atomicallyTo: file)
            let current = storage.withLock { $0 }
            if code == 0 {
                if failure != nil { current.stalled(nil) }
                return true
            }
            guard current.retries, !current.isStopping else {
                storage.withLock { $0.unsaved = SaveFailure(path: file.path, code: code) }
                return false
            }
            if failure == nil {
                failure = SaveFailure(path: file.path, code: code)
                current.stalled(failure)
            }
            guard waitToRetry(current.retryInterval) else { return false }
        }
    }

    private static func waitToRetry(_ interval: Duration) -> Bool {
        let deadline = ContinuousClock.now + interval
        while ContinuousClock.now < deadline {
            guard !storage.withLock({ $0.isStopping }) else { return false }
            Thread.sleep(forTimeInterval: min(0.1, (deadline - ContinuousClock.now) / .seconds(1)))
        }
        return !storage.withLock { $0.isStopping }
    }

    // A crash leaves the old state or the new one whole. Returns 0 or the error number.
    static func write(_ contents: Data, atomicallyTo file: URL) -> Int32 {
        let copy = file.path + ".new"
        let descriptor = open(copy, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return errno }
        var code = contents.withUnsafeBytes { writeAll($0, to: descriptor) }
        if code == 0 { code = synchronize(descriptor) }
        close(descriptor)
        if code == 0, rename(copy, file.path) != 0 { code = errno }
        guard code == 0 else {
            unlink(copy)
            return code
        }
        let folder = open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard folder >= 0 else { return errno }
        defer { close(folder) }
        return synchronize(folder)
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to descriptor: Int32) -> Int32 {
        var written = 0
        while written < bytes.count {
            let result = Darwin.write(descriptor, bytes.baseAddress?.advanced(by: written), bytes.count - written)
            if result < 0 {
                if errno == EINTR { continue }
                return errno
            }
            written += result
        }
        return 0
    }

    // F_FULLFSYNC, so that the drive's cache holds nothing back; fsync where the file system has no F_FULLFSYNC.
    private static func synchronize(_ descriptor: Int32) -> Int32 {
        while fcntl(descriptor, F_FULLFSYNC) == -1 {
            switch errno {
            case EINTR: continue
            case ENOTSUP, ENOTTY, EINVAL: return fsync(descriptor) == 0 ? 0 : errno
            case let error: return error
            }
        }
        return 0
    }
}

public enum TPMError: Error, Hashable, Sendable {
    case alreadyRunning
    case failed(String, UInt32)
    case damagedState(file: String, reason: String)
    case unreadable(file: String, reason: String)
    case unsaved(file: String, reason: String)
}

extension TPMError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .alreadyRunning:
            "This process already runs a TPM."
        case .failed(let call, let result):
            "libtpms could not start the TPM (\(call), result 0x\(String(result, radix: 16)))."
        case .damagedState(let file, let reason):
            "The TPM's state in \(file) is damaged: \(reason). Revert the machine to a snapshot, or move "
                + "\(URL(filePath: file).deletingLastPathComponent().path) out of its bundle to start it with a new "
                + "TPM, which loses the keys its system keeps there, such as BitLocker's and Windows Hello's."
        case .unreadable(let file, let reason):
            "The TPM's state in \(file) cannot be read: \(reason)"
        case .unsaved(let file, let reason):
            "The TPM cannot save its state to \(file): \(reason)."
        }
    }
}

// What libtpms's callbacks need, since they carry no context.
private struct Storage {
    var directory: URL?
    var locality: UInt8 = 0
    var retryInterval = Duration.seconds(2)
    var stalled: @Sendable (TPM.SaveFailure?) -> Void = { _ in }
    var retries = false
    var isStopping = false
    // A save that failed while libtpms started.
    var unsaved: TPM.SaveFailure?
}

private let storage = Mutex(Storage())

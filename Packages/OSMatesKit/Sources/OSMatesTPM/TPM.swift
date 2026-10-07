import CLibTPMS
import Foundation
import Synchronization

// A TPM 2.0 from libtpms, one in a process as libtpms allows, with swtpm's state files (ADR-0022).
public final class TPM: Sendable {
    // `response` is guarded by `commands`.
    private let commands = Mutex<Response>(Response())
    public let bufferSize: Int

    private struct Response: @unchecked Sendable {
        // libtpms grows this buffer as responses need and reuses it.
        var buffer: UnsafeMutablePointer<UInt8>?
        var capacity: UInt32 = 0
    }

    public init(state directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try storage.withLock { storage in
            guard storage.directory == nil else { throw TPMError.alreadyRunning }
            storage.directory = directory
        }
        do {
            try Self.check(TPMLIB_ChooseTPMVersion(TPMLIB_TPM_VERSION_2), "TPMLIB_ChooseTPMVersion")
            var callbacks = Self.callbacks
            try Self.check(TPMLIB_RegisterCallbacks(&callbacks), "TPMLIB_RegisterCallbacks")
            // A new TPM gets every command and algorithm of libtpms 0.10; one with state keeps the profile it has.
            if !FileManager.default.fileExists(atPath: Self.file(TPM_PERMANENT_ALL_NAME, in: directory).path) {
                try Self.check(TPMLIB_SetProfile(#"{"Name":"default-v1"}"#), "TPMLIB_SetProfile")
            }
            try Self.check(TPMLIB_MainInit(), "TPMLIB_MainInit")
        } catch {
            storage.withLock { $0.directory = nil }
            throw error
        }
        var minimum: UInt32 = 0
        var maximum: UInt32 = 0
        bufferSize = Int(TPMLIB_SetBufferSize(0, &minimum, &maximum))
    }

    deinit {
        TPMLIB_Terminate()
        commands.withLock { response in
            if let buffer = response.buffer { TPM_Free(buffer) }
        }
        storage.withLock { $0.directory = nil }
    }

    // Runs one command from `locality` and returns the response, which holds the TPM's own error codes.
    public func execute(_ command: Data, locality: UInt8) -> Data {
        commands.withLock { response in
            storage.withLock { $0.locality = locality }
            var input = [UInt8](command)
            var size: UInt32 = 0
            let result = TPMLIB_Process(&response.buffer, &size, &response.capacity, &input, UInt32(input.count))
            guard result == Self.success, let buffer = response.buffer else { return Self.failure }
            return Data(bytes: buffer, count: Int(size))
        }
    }

    // _TPM_Init at a platform reset: the TPM drops its volatile state and loads its NV state again. Should that
    // fail, libtpms answers every command with a failure.
    public func restart() {
        commands.withLock { _ in
            TPMLIB_Terminate()
            _ = TPMLIB_MainInit()
        }
    }

    // Asks a running command to stop early; libtpms checks for this during long ones such as key generation.
    public func cancel() {
        _ = TPMLIB_CancelCommand()
    }

    // MARK: - Callbacks

    private static let success: TPM_RESULT = 0
    private static let fail: TPM_RESULT = 9
    // TPM_RETRY tells libtpms that there is no such state yet.
    private static let retry: TPM_RESULT = 0x800

    // TPM_RC_FAILURE in a response header, for when libtpms cannot process a command at all.
    private static let failure = Data([0x80, 0x01, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x01, 0x01])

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
            let file = TPM.file(String(cString: name), in: directory)
            guard FileManager.default.fileExists(atPath: file.path) else { return TPM.retry }
            guard let contents = try? Data(contentsOf: file), TPM_Malloc(data, UInt32(contents.count)) == TPM.success,
                let buffer = data.pointee
            else { return TPM.fail }
            contents.copyBytes(to: buffer, count: contents.count)
            length.pointee = UInt32(contents.count)
            return TPM.success
        },
        tpm_nvram_storedata: { data, length, _, name in
            guard let data, let name, let directory = storage.withLock({ $0.directory }) else { return TPM.fail }
            let contents = Data(bytes: data, count: Int(length))
            return (try? TPM.store(contents, at: TPM.file(String(cString: name), in: directory))) == nil
                ? TPM.fail : TPM.success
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

    // The permanent state must survive a crash whole: write a copy, flush it to the disk, then replace the file.
    private static func store(_ contents: Data, at file: URL) throws {
        let copy = file.appendingPathExtension("new")
        FileManager.default.createFile(atPath: copy.path, contents: nil)
        let handle = try FileHandle(forWritingTo: copy)
        try handle.write(contentsOf: contents)
        try handle.synchronize()
        try handle.close()
        _ = try FileManager.default.replaceItemAt(file, withItemAt: copy)
    }
}

public enum TPMError: Error, Hashable, Sendable {
    case alreadyRunning
    case failed(String, UInt32)
}

extension TPMError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .alreadyRunning: "This process already runs a TPM."
        case .failed(let call, let result): "\(call) failed with TPM result 0x\(String(result, radix: 16))."
        }
    }
}

// What libtpms's callbacks, which carry no context, need: where the state is and which locality asks.
private struct Storage {
    var directory: URL?
    var locality: UInt8 = 0
}

private let storage = Mutex(Storage())

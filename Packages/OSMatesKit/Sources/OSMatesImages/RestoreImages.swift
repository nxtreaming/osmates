import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization

// A lookup of the newest image runs in its own process: one whose installation service ended fails them (ADR-0068).
public struct RestoreImages: RestoreImageCatalog {
    public static let argument = "--latest-restore-image"

    let executable: URL

    public init(executable: URL) {
        self.executable = executable
    }

    public func latest() async throws -> RestoreImage {
        let process = Process()
        process.executableURL = executable
        process.arguments = [Self.argument]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ImageError.restoreImageLookupFailed(error.localizedDescription))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        // The lookup prints one line each way, which the pipes hold until it is read here.
        let printed = output.fileHandleForReading.readDataToEndOfFile()
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationReason == .exit, process.terminationStatus == EXIT_SUCCESS else {
            throw ImageError.restoreImageLookupFailed(
                said.isEmpty ? "The lookup ended with status \(process.terminationStatus)." : said)
        }
        do {
            return try JSONDecoder().decode(RestoreImage.self, from: printed)
        } catch {
            throw ImageError.restoreImageLookupFailed("The lookup printed no restore image: \(error)")
        }
    }

    // Loading a restore image needs the com.apple.security.virtualization entitlement, which osmatesd has. One the
    // framework cannot read, or that this Mac cannot run, is the wrong file (ADR-0104).
    public func image(at file: URL) async throws -> RestoreImage {
        let image: VZMacOSRestoreImage
        do {
            image = try await VZMacOSRestoreImage.image(from: file)
        } catch let error as NSError where error.domain == VZErrorDomain {
            throw RestoreImageProblem(frameworkCode: error.code) ?? error
        }
        return try Self.describe(image)
    }

    // A bundle's file is read bounded, as a regular file and without following a link, before Virtualization.framework
    // parses it; anything else is left to the worker (ADR-0132).
    public func runs(hardwareModelAt file: URL) async -> Bool? {
        guard let data = Self.smallRegularFile(at: file, limit: Self.hardwareModelLimit),
            let model = VZMacHardwareModel(dataRepresentation: data)
        else { return nil }
        return model.isSupported
    }

    static let hardwareModelLimit = 64 << 10

    static func smallRegularFile(at file: URL, limit: Int) -> Data? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size <= limit,
            let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return nil }
        return data
    }

    public static func answerLatest() async -> Int32 {
        do {
            FileHandle.standardOutput.write(
                try JSONEncoder().encode(try describe(await VZMacOSRestoreImage.latestSupported)))
            return EXIT_SUCCESS
        } catch {
            FileHandle.standardError.write(Data(String(describing: error).utf8))
            return EXIT_FAILURE
        }
    }

    private static func describe(_ image: VZMacOSRestoreImage) throws -> RestoreImage {
        guard let requirements = image.mostFeaturefulSupportedConfiguration, requirements.hardwareModel.isSupported
        else { throw RestoreImageProblem.unsupported(build: image.buildVersion) }
        let version = image.operatingSystemVersion
        return RestoreImage(
            url: image.url,
            build: image.buildVersion,
            version: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            minimumCPUCount: requirements.minimumSupportedCPUCount,
            minimumMemorySize: requirements.minimumSupportedMemorySize
        )
    }
}

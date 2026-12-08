import Foundation
import OSMatesTesting
import Testing

// One APFS volume for a suite, attached before its first test and ejected after its last; its tests reach it as
// `SharedVolume.current` and leave it as they found it.
struct SharedVolume: SuiteTrait, TestScoping {
    @TaskLocal static var current: AttachedVolume?

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-volume-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await AttachedVolume.attach(in: folder) { volume in
            try await Self.$current.withValue(volume) { try await function() }
        }
    }
}

extension Trait where Self == SharedVolume {
    static var sharedVolume: Self { SharedVolume() }
}

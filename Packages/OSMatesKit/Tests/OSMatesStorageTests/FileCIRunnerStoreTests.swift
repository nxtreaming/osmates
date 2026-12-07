import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The pools and the runners GitHub still has outlive osmatesd, beside its other records (ADR-0184).
@Suite struct FileCIRunnerStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-runners-\(UUID().uuidString)")
    var store: FileCIRunnerStore {
        FileCIRunnerStore(file: folder.appending(path: "OSMates/\(CIRunnerRecord.file)"))
    }

    @Test func namesACredentialOnly() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let pool = CIRunnerPool(
            name: "linux-ci", source: "debian-ci", slots: 2,
            github: GitHubRunnerScope(owner: "octo-org", repository: "app"), credential: "github-runners",
            labels: ["gpu"])
        let record = CIRunnerRecord(
            pools: [pool],
            registrations: [
                CIRunnerRegistration(
                    pool: pool.name, runner: 23, github: pool.github, api: pool.api, credential: pool.credential)
            ])

        try store.save(record)

        #expect(try store.load() == record)
        let text = try String(contentsOf: store.file, encoding: .utf8)
        #expect(!text.contains("github_pat"), "a credential by its name only")
    }

}

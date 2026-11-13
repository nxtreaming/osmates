import Foundation
import OSMatesDomain
import OSMatesPlatform
import Testing

// ADR-0195: only values the system forces count, and a Debug build's test profile reads as installed or closes every
// key when it can't be read.
@Suite struct ManagedPreferencesTests {
    static let reference = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "docs/reference")

    @Test func aDomainNoProfileManagesHasNoKeys() {
        let preferences = ManagedPreferences(domain: "com.osmates.OSMates.Tests.\(UUID().uuidString)")

        #expect(preferences.forcedValues().isEmpty)
        #expect(preferences.managedPolicy() == .unmanaged)
    }

    @Test func theTestProfileReadsAsInstalled() {
        let policy = ManagedPreferences(profile: Self.reference.appending(path: "managed-preferences.mobileconfig"))
            .managedPolicy()

        #expect(policy.problems.isEmpty)
        #expect(policy.shares == false && policy.remoteLocal == true && policy.requiredEgress == .allowlist)
    }

    @Test func aTestProfileThatCannotBeReadClosesEveryKey() {
        let policy = ManagedPreferences(profile: URL(filePath: "/nonexistent/\(UUID().uuidString).mobileconfig"))
            .managedPolicy()

        #expect(ManagedKey.allCases.filter { $0.kind == .boolean }.allSatisfy { !policy.allows($0) })
        #expect(policy.requiredEgress == .blocked)
        #expect(policy.problems.count == 1)
    }
}

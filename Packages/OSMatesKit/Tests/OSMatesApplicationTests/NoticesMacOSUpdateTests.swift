import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A macOS machine the watch could not save while Software Update offers it an update: the person hears once for each
// machine and offered version, with Show Snapshots, though the watch tries every 30 minutes (ADR-0133).
extension NoticesTests {
    @Test func aMacOSUpdateWithoutASaveIsToldOncePerVersion() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "mac")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        let offered = MacOSVersion("27.2")
        let reason = "There is not enough room on Macintosh HD to save mac."

        note(notices, .macOSUpdateNotSaved(offered: offered, reason: reason), id, "mac")
        note(notices, .macOSUpdateNotSaved(offered: offered, reason: reason), id, "mac", after: 1800)
        note(notices, .macOSUpdateNotSaved(offered: MacOSVersion("27.3"), reason: reason), id, "mac", after: 3600)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        try await settle(notices)

        #expect(seen.map(\.id) == [.macOSSave(id, offered: offered), .macOSSave(id, offered: MacOSVersion("27.3"))])
        let first = try #require(seen.first)
        #expect(first.subject == .macOSUpdateNotSaved(machine: id, name: "mac", offered: offered, reason: reason))
        #expect(first.title == "mac wasn’t saved before macOS 27.2")
        #expect(first.body.hasPrefix(reason + " OSMates tries again in 30 minutes."))
        #expect(first.category == Notice.category(of: [.snapshots]))
        #expect(Notice.categories.contains(first.category))
        #expect(first.machine == id && first.isWithdrawable)

        note(notices, .deleted, id, "mac")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            try await current(notices).allSatisfy(\.isWithdrawn)
        }
    }
}

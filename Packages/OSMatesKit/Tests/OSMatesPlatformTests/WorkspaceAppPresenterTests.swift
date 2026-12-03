import Foundation
import Testing

@testable import OSMatesPlatform

// osmatesd opens the copy it runs from, which alone reads its questions, also while another copy runs (ADR-0077 point
// 7); an earlier build at its own path is brought forward instead (ADR-0093 point 5).
@Suite struct WorkspaceAppPresenterTests {
    let own = URL(filePath: "/Applications/OSMates.app")

    @Test func anotherCopyRunningGetsTheDaemonsCopyAnInstanceOfItsOwn() {
        #expect(
            WorkspaceAppPresenter.needsOwnInstance(of: own, running: [URL(filePath: "/Users/me/Build/OSMates.app")]))
    }

    @Test func noCopyOrItsOwnCopyRunningOpensAsBefore() {
        #expect(!WorkspaceAppPresenter.needsOwnInstance(of: own, running: []))
        #expect(
            !WorkspaceAppPresenter.needsOwnInstance(of: own, running: [URL(filePath: "/Applications/OSMates.app/")]))
        #expect(
            !WorkspaceAppPresenter.needsOwnInstance(
                of: own,
                running: [URL(filePath: "/Users/me/Build/OSMates.app"), URL(filePath: "/Applications/./OSMates.app")]))
    }
}

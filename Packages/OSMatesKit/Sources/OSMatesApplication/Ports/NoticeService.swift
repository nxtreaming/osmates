import Foundation
import OSMatesDomain

// What the app asks osmatesd of notices; only the app's service may send either (ADR-0110 point 2).
public protocol NoticeService: Sendable {
    // Notices changed after `sequence`, waiting up to 30 seconds for one; `delivering` says whether macOS lets the app
    // notify.
    func notices(after sequence: UInt64?, waiting wait: Duration, delivering: Bool) async throws -> NoticePage
    // Posted or skipped: the app never posts it again. `sequence` is the page's, so that a notice published again
    // under its id since stays due.
    func handleNotice(_ id: NoticeID, sequence: UInt64) async throws
}

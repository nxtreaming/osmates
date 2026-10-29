import Foundation

// Opens the app for a notice when no app follows them (ADR-0110 point 3).
public protocol NoticePresenter: Sendable {
    // Hidden and not brought forward; nothing when an app of OSMates' bundle identifier runs.
    func openAppHidden() async
}

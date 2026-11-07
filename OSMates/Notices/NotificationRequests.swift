import OSMatesPresentation
import UserNotifications
import os

// Every request goes to the notification center through here: one it refuses is logged with its identifier and asked
// for once more (ADR-0110, B-D02).
@MainActor
enum NotificationRequests {
    static let retry = Duration.seconds(2)

    static func add(_ request: UNNotificationRequest, logger: Logger) async {
        await NotificationPosting.post(
            request.identifier, retryingAfter: retry, adding(request), refused: refused(logger))
    }

    // A post its withdrawal cancels.
    static func post(_ request: UNNotificationRequest, in posts: NotificationPosts, logger: Logger) {
        posts.post(request.identifier, adding(request), refused: refused(logger))
    }

    private static func adding(_ request: UNNotificationRequest) -> @MainActor () async throws -> Void {
        { try await UNUserNotificationCenter.current().add(request) }
    }

    private static func refused(_ logger: Logger) -> NotificationPosting.Refused {
        { identifier, error, retries in
            let next = retries ? "asking again" : "giving up"
            logger.error(
                "The notification \(identifier, privacy: .public) was not posted, \(next, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
    }
}

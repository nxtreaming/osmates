import Foundation
import OSMatesPresentation
import Testing

// B-D02: a notification the center refuses is asked for once more, and each refusal is reported with its identifier.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NotificationPostingTests {
    struct Refusal: Error {}

    final class Center {
        var refusals: Int
        var asked = 0
        var reported: [(String, Bool)] = []

        init(refusals: Int) {
            self.refusals = refusals
        }

        func add() throws {
            asked += 1
            if refusals > 0 {
                refusals -= 1
                throw Refusal()
            }
        }
    }

    func post(_ center: Center, wait: Duration = .milliseconds(10)) async -> Bool {
        await NotificationPosting.post("ready-1", retryingAfter: wait) {
            try center.add()
        } refused: { identifier, error, retries in
            #expect(error is Refusal)
            center.reported.append((identifier, retries))
        }
    }

    @Test func postsOnceWhenTheCenterTakesIt() async {
        let center = Center(refusals: 0)

        #expect(await post(center))
        #expect(center.asked == 1 && center.reported.isEmpty)
    }

    @Test func asksOnceMoreAfterARefusal() async {
        let center = Center(refusals: 1)

        #expect(await post(center))
        #expect(center.asked == 2)
        #expect(center.reported.map(\.0) == ["ready-1"] && center.reported.map(\.1) == [true])
    }

    @Test func reportsBothRefusalsAndStops() async {
        let center = Center(refusals: 5)

        #expect(await !post(center))
        #expect(center.asked == 2)
        #expect(center.reported.map(\.0) == ["ready-1", "ready-1"] && center.reported.map(\.1) == [true, false])
    }

    // A notice osmatesd withdrew meanwhile cancels its post, which then asks no more.
    @Test func aCancelledPostIsNotAskedForAgain() async {
        let center = Center(refusals: 5)
        let posting = Task { await post(center, wait: .seconds(30)) }
        while center.asked == 0 {
            await Task.yield()
        }

        posting.cancel()

        #expect(await !posting.value)
        #expect(center.asked == 1)
    }

    func post(_ center: Center, in posts: NotificationPosts, as identifier: String = "approval-1") -> Task<Void, Never>
    {
        posts.post(identifier) {
            try center.add()
        } refused: { identifier, _, retries in
            center.reported.append((identifier, retries))
        }
    }

    // A question answered while its post waits for its second try is not posted after all.
    @Test func aWithdrawalDuringTheWaitForTheSecondTryAsksNoMore() async {
        let center = Center(refusals: 1)
        let posts = NotificationPosts(retryingAfter: .seconds(30))
        let posting = post(center, in: posts)
        while center.reported.isEmpty {
            await Task.yield()
        }

        posts.withdraw("approval-1")

        await posting.value
        #expect(center.asked == 1 && center.reported.map(\.1) == [true])
    }

    // The person's answer to the request for permission, which a cancelled wait does not cut short.
    @MainActor
    final class Permission {
        var answer: CheckedContinuation<Void, Never>?

        func ask() async {
            await withCheckedContinuation { answer = $0 }
        }
    }

    // Nor is one that ended while the person was asked for permission.
    @Test func aWithdrawalBeforeItIsReadyPostsNothing() async {
        let center = Center(refusals: 0)
        let permission = Permission()
        let posts = NotificationPosts(retryingAfter: .milliseconds(10)) { await permission.ask() }
        let posting = post(center, in: posts)
        while permission.answer == nil {
            await Task.yield()
        }

        posts.withdraw("approval-1")
        permission.answer?.resume()

        await posting.value
        #expect(center.asked == 0 && center.reported.isEmpty)
    }

    @Test func aWithdrawalLeavesOtherPostsAndALaterOneOfTheSameIdentifier() async {
        let center = Center(refusals: 0)
        let posts = NotificationPosts(retryingAfter: .milliseconds(10))
        let other = post(center, in: posts, as: "approval-2")
        let withdrawn = post(center, in: posts)

        posts.withdraw("approval-1")
        let again = post(center, in: posts)

        for posting in [other, withdrawn, again] {
            await posting.value
        }
        #expect(center.asked == 2)
    }
}

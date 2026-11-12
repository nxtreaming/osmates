import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPresentation

// A cloud client waiting for the person's approval on this Mac (ADR-0194).
@MainActor @Suite(.timeLimit(.minutes(1))) struct CloudConsentsModelTests {
    static func consent(_ name: String) -> CloudConsent {
        CloudConsent(
            client: CloudClientFacts(
                clientID: "osmc-0123456789abcdef0123456789abcdef", name: name, redirectHost: "claude.ai",
                documentHost: nil, localhostOnly: false),
            profile: .operator, passkey: "iPhone", requestedAt: .now, expiresAt: .now.addingTimeInterval(300))
    }

    func eventually(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func aNewClientIsAnnouncedAndOneAnsweredIsWithdrawn() async throws {
        let service = FakeCloudClientService()
        var announced: [CloudConsentID] = []
        var withdrawn: [CloudConsentID] = []
        let model = CloudConsentsModel(
            service: service,
            alerts: CloudConsentsModel.Alerts(
                announce: { announced.append($0.id) }, withdraw: { withdrawn.append($0) }),
            timing: CloudConsentsModel.Timing(wait: .milliseconds(50), retry: .milliseconds(10)))
        let claude = Self.consent("Claude")
        let chatGPT = Self.consent("ChatGPT")
        service.wait([claude, chatGPT])
        let following = model.follow()
        defer { following.cancel() }
        await eventually { model.pending.count == 2 }
        #expect(announced == [claude.id, chatGPT.id] && model.current?.id == claude.id)

        #expect(model.open(chatGPT.id.url) && model.current?.id == chatGPT.id)
        #expect(!model.open(CloudConsentID().url))
        await model.answer(chatGPT, allow: false)
        #expect(service.answers.map(\.0) == [chatGPT.id] && service.answers.first?.1 == false)
        #expect(withdrawn == [chatGPT.id] && model.current?.id == claude.id)

        service.wait([])
        await eventually { model.pending.isEmpty }
        #expect(withdrawn == [chatGPT.id, claude.id] && model.current == nil)
    }
}

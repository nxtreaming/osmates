import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPresentation

// The Agent Question window's questions: this Mac's from the oldest, then a paired Mac's, the one asked for first, each
// answered through the Mac that asked (ADR-0077 point 7, ADR-0151 point 7, ADR-0155 point 11).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AgentQuestionsTests {
    let channel = FakeLineChannel()

    func questions() async throws -> (AgentQuestions, ApprovalModelTests.Questions) {
        let local = ApprovalModelTests.Questions()
        let channel = channel
        let remoteMacs = RemoteMacsModel(
            devices: FakeRemoteDeviceService(
                devices: RemoteDevices(thisMac: nil, paired: [], reached: [RemoteMacsModelTests.studio])),
            connect: { _ in channel },
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        await remoteMacs.reload()
        return (AgentQuestions(approvals: ApprovalModel(access: local), remoteMacs: remoteMacs), local)
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func thisMacsQuestionsComeFirstUntilAnotherIsAskedFor() async throws {
        let (questions, _) = try await questions()
        let first = ApprovalModelTests.question(1)
        let second = ApprovalModelTests.question(2)
        questions.approvals.take([first, second])
        let paired = ApprovalModelTests.question(3)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([paired])))
        try await eventually { questions.all.count == 3 }

        #expect(questions.all.map(\.question.id) == [first.id, second.id, paired.id])
        #expect(questions.current?.question.id == first.id && questions.others == 2)
        let fromStudio = try #require(questions.all.last)
        #expect(fromStudio.macName == "Studio" && fromStudio.mac == RemoteMacsModelTests.studio.id)

        #expect(questions.open(fromStudio.link))
        #expect(questions.current?.id == fromStudio.id, "a paired Mac's link brings its question before this Mac's")
        #expect(questions.show(try #require(questions.all.last)))
        #expect(questions.current?.question.id == second.id)
        #expect(questions.open(first.id.url))
        #expect(questions.current?.question.id == first.id)
    }

    // A link only brings a question forward: one no longer open, or anything else, changes nothing.
    @Test func aLinkToAQuestionNoLongerOpenChangesNothing() async throws {
        let (questions, _) = try await questions()
        let open = ApprovalModelTests.question(1)
        questions.approvals.take([open])

        #expect(!questions.open(ApprovalID().url))
        #expect(!questions.open(RemoteApprovalLink(mac: RemoteDeviceID(), question: open.id).url))
        #expect(!questions.open(URL(string: "osmates://machine/\(VirtualMachineID())")!))
        #expect(questions.current?.question.id == open.id)
    }

    // Closing the window answers nothing; Don't Allow and Allow answer through the Mac that asked.
    @Test func eachQuestionIsAnsweredWhereItWasAsked() async throws {
        let (questions, local) = try await questions()
        let mine = ApprovalModelTests.question(1)
        questions.approvals.take([mine])
        let paired = ApprovalModelTests.question(2)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([paired])))
        try await eventually { questions.all.count == 2 }

        questions.isOnScreen = true
        questions.isOnScreen = false
        #expect(questions.all.count == 2 && local.answers.withLock { $0.isEmpty })

        let current = try #require(questions.current)
        try await questions.answer(current, with: .deny)
        #expect(local.answers.withLock { $0.map(\.0) } == [mine.id])

        let remote = try #require(questions.current)
        #expect(remote.mac == RemoteMacsModelTests.studio.id)
        let answering = Task { try await questions.answer(remote, with: .allow(duration: nil)) }
        try await eventually {
            channel.sent == [DeviceFrames.encode(DeviceEventRequest.answer(paired.id, .allow(duration: nil)))]
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.answered(paired.id, failure: nil)))
        try await answering.value
        #expect(questions.current == nil && questions.others == 0)
    }

    // Don't Allow from a notification answers by its link with no window open; one the Mac that asked did not take is
    // kept with why for the window, until the window answers (B-D21).
    @Test func aNotificationsDontAllowThatFailsWaitsInTheWindowWithWhy() async throws {
        let (questions, local) = try await questions()
        let mine = ApprovalModelTests.question(1)
        questions.approvals.take([mine])
        let paired = ApprovalModelTests.question(2)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([paired])))
        try await eventually { questions.all.count == 2 }

        #expect(await questions.deny(mine.id.url))
        #expect(local.answers.withLock { $0.map(\.0) } == [mine.id] && questions.refusals.isEmpty)

        let unpaired = RemoteApprovalLink(mac: RemoteDeviceID(), question: paired.id)
        #expect(await !questions.deny(unpaired.url))
        #expect(questions.refusals[WaitingQuestion.id(paired.id, mac: unpaired.mac)] != nil)

        let link = RemoteApprovalLink(mac: RemoteMacsModelTests.studio.id, question: paired.id)
        let denying = Task { await questions.deny(link.url) }
        try await eventually { channel.sent.count == 1 }
        channel.deliver(DeviceFrames.encode(DeviceEvent.answered(paired.id, failure: "osmatesd did not answer")))
        #expect(await !denying.value)
        let waiting = try #require(questions.current)
        #expect(waiting.question.id == paired.id)
        #expect(questions.refusals[waiting.id]?.description.contains("osmatesd did not answer") == true)

        let answering = Task { try await questions.answer(waiting, with: .deny) }
        try await eventually { questions.refusals[waiting.id] == nil && channel.sent.count == 2 }
        channel.deliver(DeviceFrames.encode(DeviceEvent.answered(paired.id, failure: nil)))
        try await answering.value
        #expect(questions.current == nil)
    }
}

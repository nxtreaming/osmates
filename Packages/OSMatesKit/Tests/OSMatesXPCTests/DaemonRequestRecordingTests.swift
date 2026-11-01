import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

// Which of an agent's requests can change the screen, what a reply leaves a recording, and a perform's pointer
// (ADR-0101 points 3 and 5).
@Suite struct DaemonRequestRecordingTests {
    @Test func changesScreenUnlessReadOnly() {
        for request in DaemonRequestAuditTests.everything {
            if case .guest = request { continue }
            #expect(request.changesScreen == !request.isReadOnly, "\(request)")
        }
        let id = DaemonRequestAuditTests.id
        #expect(DaemonRequest.perform([.type("x")], machine: id, frame: nil).changesScreen)
        #expect(DaemonRequest.guest(.elementAction(ElementAction(ref: "e", kind: .invoke)), machine: id).changesScreen)
        #expect(DaemonRequest.startJob(.deleteMachine("dev"), source: nil).changesScreen)
        #expect(!DaemonRequest.screenshot(id).changesScreen)
        #expect(!DaemonRequest.guest(.accessibilityTree(AccessibilityTreeRequest()), machine: id).changesScreen)
        #expect(!DaemonRequest.guest(.readFile(path: "/x", offset: 0, length: 1), machine: id).changesScreen)
    }

    @Test func recordsScreenshotTreeAndRefusalReplies() {
        let shot = Screenshot(
            png: Data([1]), width: 1, height: 1, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 2))
        let tree = AccessibilityTree(displayWidth: 1, displayHeight: 1, scope: .focused, elements: [], walked: 0)
        #expect(DaemonReply.screenshot(shot).recorded == .screenshot(shot))
        #expect(DaemonReply.guest(.accessibilityTree(tree)).recorded == .tree(tree))
        #expect(
            DaemonReply.failure(.notPermitted(PermissionDenial(operation: "x", reason: .personOnly))).recorded
                == .refused)
        #expect(
            DaemonReply.failure(.approvalPending(ApprovalTicket(id: ApprovalID(), summary: "x", expiresAt: .now)))
                .recorded == .refused)
        #expect(DaemonReply.failure(.noSuchJob("j")).recorded == .failed)
        #expect(DaemonReply.rejected("no").recorded == .failed)
        #expect(DaemonReply.done.recorded == .ok && DaemonReply.guest(.done).recorded == .ok)
    }

    @Test func takesThePointerActionsOfAPerform() {
        let point = DisplayPoint(x: 1, y: 1)
        let actions: [InputAction] =
            [.type("secret-61"), .paste("paste-62"), .press(Keystroke(.a))]
            + Array(repeating: .click(at: point, button: .left, count: 1, modifiers: []), count: 70)
        let (pointer, more) = DaemonRequest.perform(actions, machine: DaemonRequestAuditTests.id, frame: nil)
            .recordedPointer
        #expect(pointer.count == 64 && more == 6)
        #expect(!"\(pointer)".contains("secret-61") && !"\(pointer)".contains("paste-62"))
        #expect(DaemonRequest.screenshot(DaemonRequestAuditTests.id).recordedPointer.actions.isEmpty)
        let exec = DaemonRequest.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["/bin/sh", "-c", "secret"]), input: nil), source: nil
        )
        #expect(exec.recordedProgram == "/bin/sh")
    }
}

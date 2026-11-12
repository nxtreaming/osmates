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
        #expect(!DaemonRequest.screenshot(id, display: 0).changesScreen)
        #expect(
            !DaemonRequest.guest(.accessibilityTree(.tree(AccessibilityTreeRequest(), mode: .full)), machine: id)
                .changesScreen)
        #expect(!DaemonRequest.guest(.readFile(path: "/x", offset: 0, length: 1), machine: id).changesScreen)
        #expect(!DaemonRequest.guest(.loginFocus(wait: .seconds(3)), machine: id).changesScreen)
    }

    @Test func recordsScreenshotTreeAndRefusalReplies() {
        let shot = Screenshot(
            png: Data([1]), width: 1, height: 1, frame: FrameID(epoch: DisplayEpoch(rawValue: 1), number: 2))
        let tree = AccessibilityTree(displayWidth: 1, displayHeight: 1, scope: .focused, elements: [], walked: 0)
        #expect(DaemonReply.screenshot(shot).recorded == .screenshot(shot))
        #expect(
            DaemonReply.guest(.accessibilityTree(AccessibilityRead(id: "0a1b2c3d", mode: .full, tree: tree))).recorded
                == .tree(tree))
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

    // A lean read keeps its tree in its mode; a read of changes keeps none, as its agent received no tree (ADR-0142).
    @Test func aLeanReadRecordsItsTreeAndChangesNone() {
        let skeleton = AccessibilityTree(
            displayWidth: 1, displayHeight: 1, scope: .focused,
            elements: [
                AccessibilityElement(ref: "kqzxw1", depth: 0, role: .window, native: "Window", name: "W", children: 0)
            ],
            walked: 2)
        let lean = AccessibilityRead(id: "0a1b2c3d", mode: .skeleton, tree: skeleton)
        #expect(DaemonReply.guest(.accessibilityTree(lean)).recorded == .tree(skeleton))
        let changes = AccessibilityChanges(
            since: "3f9a0c21", displayWidth: 1, displayHeight: 1, scope: .focused, walked: 2, listed: 1,
            elapsed: .milliseconds(3), unchanged: 1)
        let read = AccessibilityRead(id: "0a1b2c3d", mode: .skeleton, changes: changes)
        #expect(DaemonReply.guest(.accessibilityTree(read)).recorded == .ok)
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
        #expect(DaemonRequest.screenshot(DaemonRequestAuditTests.id, display: 0).recordedPointer.actions.isEmpty)
        let exec = DaemonRequest.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["/bin/sh", "-c", "secret"]), input: nil), source: nil
        )
        #expect(exec.recordedProgram == "/bin/sh")
    }
}

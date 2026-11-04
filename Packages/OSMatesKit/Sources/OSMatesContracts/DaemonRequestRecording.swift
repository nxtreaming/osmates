import Foundation
import OSMatesApplication
import OSMatesDomain

// What a recording needs of an agent's request and its reply (ADR-0101).
extension DaemonRequest {
    // Not read-only, but for the guest requests that only read (ADR-0101 point 5).
    public var changesScreen: Bool {
        switch self {
        case .guest(let request, _):
            switch request {
            case .startProcess, .writeInput, .signalProcess, .releaseProcess, .writeFile, .stageClipboard,
                .setClipboard, .elementAction:
                true
            case .readFile, .fileStatus, .fileDigest, .info, .sessionState, .loginFocus, .clipboardState,
                .readClipboard, .readOutput, .waitForProcess, .accessibilityTree:
                false
            }
        default:
            !isReadOnly
        }
    }

    // A perform's first 64 pointer actions and how many more; never a key or text.
    public var recordedPointer: (actions: [RecordedPointer], more: Int) {
        guard case .perform(let actions, _, _) = self else { return ([], 0) }
        let taken = RecordedPointer.taken(from: actions)
        return (taken.pointer, taken.more)
    }

    // As the trail keeps it.
    public var recordedProgram: String? {
        guard case .startJob(let request, _) = self else { return nil }
        switch request {
        case .execute(_, let process, _): return AuditDetail.exec(process)["program"]?.string
        case .run(let run): return AuditDetail.exec(run.process)["program"]?.string
        default: return nil
        }
    }
}

extension DaemonReply {
    // A refusal or a question keeps nothing; a screenshot and a guest's tree in its read's mode are kept as they are,
    // and a read of changes keeps none, as its agent received no tree (ADR-0142).
    public var recorded: RecordedReply {
        switch auditOutcome(keepingText: false).0.result {
        case .refused, .asked: return .refused
        case .failed, .cancelled: return .failed
        case .ok: break
        }
        switch self {
        case .screenshot(let screenshot): return .screenshot(screenshot)
        case .guest(.accessibilityTree(let read)): return read.tree.map(RecordedReply.tree) ?? .ok
        default: return .ok
        }
    }
}

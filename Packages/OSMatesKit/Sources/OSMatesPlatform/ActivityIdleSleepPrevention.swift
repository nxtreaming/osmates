import Foundation
import OSMatesApplication
import Synchronization

// A ProcessInfo activity that keeps the Mac from idle sleep, which `pmset -g assertions` lists as
// PreventUserIdleSystemSleep under the process with its reason (ADR-0109). The display still sleeps.
public final class ActivityIdleSleepPrevention: IdleSleepPrevention {
    private let activity = Mutex<(any NSObjectProtocol)?>(nil)

    public init() {}

    deinit {
        prevent(false, reason: "")
    }

    public func prevent(_ prevents: Bool, reason: String) {
        activity.withLock { activity in
            if prevents, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: reason)
            } else if !prevents, let held = activity {
                ProcessInfo.processInfo.endActivity(held)
                activity = nil
            }
        }
    }
}

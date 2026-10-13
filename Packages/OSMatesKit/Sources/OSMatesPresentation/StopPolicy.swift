import Foundation

// A stop through osmatesd ends the worker, so that agent-driven stops leave no windows behind (ADR-0048).
public enum StopPolicy {
    // `isTerminating`: osmatesd asked the worker to end, or the person quit it.
    public static func keepsWindow(isTerminating: Bool, windowIsVisible: Bool, traits: MachineTraits) -> Bool {
        !isTerminating && windowIsVisible && traits.canStartAgain
    }
}

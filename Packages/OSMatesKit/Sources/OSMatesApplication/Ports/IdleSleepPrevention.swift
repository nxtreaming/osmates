// Whether the process keeps the Mac from sleeping for lack of the person's input (ADR-0109). A closed lid, the Apple
// menu's Sleep and a low battery sleep the Mac anyway.
public protocol IdleSleepPrevention: Sendable {
    func prevent(_ prevents: Bool, reason: String)
}

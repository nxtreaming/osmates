// A closure held bare in a Mutex gains two reabstraction thunks at each withLock, until calling it overflows (FX-32).
struct Callback: Sendable {
    let run: @Sendable () -> Void
}

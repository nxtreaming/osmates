// A closure stored directly in a Mutex gains two reabstraction thunks at each withLock, eventually overflowing the
// stack when called. Wrapping it in a struct avoids the thunks (ADR-0048).
struct Callback: Sendable {
    let run: @Sendable () -> Void
}

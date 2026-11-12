import AppIntents

// Each on its own intent type: App Shortcuts keep no preset parameter value (ADR-0180).
struct OSMatesShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartMachineIntent(),
            phrases: ["Start \(\.$machine) in \(.applicationName)", "Start a machine in \(.applicationName)"],
            shortTitle: "Start Machine", systemImageName: "play.fill")
        AppShortcut(
            intent: ShutDownMachineIntent(),
            phrases: ["Shut down \(\.$machine) in \(.applicationName)", "Stop \(\.$machine) in \(.applicationName)"],
            shortTitle: "Shut Down Machine", systemImageName: "power")
        AppShortcut(
            intent: SuspendMachineIntent(), phrases: ["Suspend \(\.$machine) in \(.applicationName)"],
            shortTitle: "Suspend Machine", systemImageName: "moon.zzz")
        AppShortcut(
            intent: TakeSnapshotIntent(),
            phrases: [
                "Take a snapshot of \(\.$machine) in \(.applicationName)",
                "Snapshot \(\.$machine) in \(.applicationName)",
            ], shortTitle: "Take Snapshot", systemImageName: "camera")
    }
}

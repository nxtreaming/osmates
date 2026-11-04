// The Settings window's tab, which it keeps as Apple's own settings windows do; a stored tab that is no longer one
// opens General (ADR-0141).
enum SettingsPane: String {
    static let storageKey = "SettingsPane"

    case general, updates, privacy, remote
}

// The Settings window's tab, which it keeps as Apple's own settings windows do; opening a license file picks License.
enum SettingsPane: String {
    static let storageKey = "SettingsPane"

    case general, updates, privacy, license
}

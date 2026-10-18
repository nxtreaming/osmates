import SystemConfiguration

// The Mac's name on the local network, as `<name>.local` and Sharing settings show it.
public enum LocalHostName {
    public static func current() -> String {
        SCDynamicStoreCopyLocalHostName(nil) as String? ?? ""
    }
}

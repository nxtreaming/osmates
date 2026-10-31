import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac this repository is made on: en_VN in Asia/Ho_Chi_Minh, with the ABC layout alone.
public final class FakeHostLocale: HostLocaleSource {
    public static let vietnam = HostLocale(
        timeZone: "Asia/Ho_Chi_Minh", language: "en", region: "VN",
        keyboards: [HostKeyboardLayout(id: "com.apple.keylayout.ABC", languages: ["en"], isASCIICapable: true)])

    private let locale: Mutex<HostLocale>

    public init(_ locale: HostLocale = vietnam) {
        self.locale = Mutex(locale)
    }

    public func set(_ locale: HostLocale) {
        self.locale.withLock { $0 = locale }
    }

    public func current() async -> HostLocale {
        locale.withLock { $0 }
    }
}

import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > License: the file on this Mac, and the last change asked of it (ADR-0095 point 7). Nothing else in the
// app reads it.
@MainActor
@Observable
public final class LicenseModel {
    public enum Change: Hashable, Sendable {
        case installed(License)
        case refused(LicenseError)
    }

    public private(set) var state = LicenseState()
    public private(set) var lastChange: Change?
    @ObservationIgnored private let licensing: Licensing
    @ObservationIgnored private let read: @Sendable (URL) async throws(LicenseError) -> Data
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(
        licensing: Licensing, read: @escaping @Sendable (URL) async throws(LicenseError) -> Data,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.licensing = licensing
        self.read = read
        self.now = now
        reload()
    }

    // Also when the app becomes active, so a file `osmates license install` added shows.
    public func reload() {
        state = licensing.state(at: now())
    }

    // A file opened from Finder, the file importer or a drop.
    public func install(fileAt url: URL) async {
        do throws(LicenseError) {
            let contents = try await read(url)
            lastChange = .installed(try licensing.install(contents: contents))
        } catch {
            lastChange = .refused(error)
        }
        reload()
    }

    public func remove() {
        do throws(LicenseError) {
            try licensing.remove()
            lastChange = nil
        } catch {
            lastChange = .refused(error)
        }
        reload()
    }
}

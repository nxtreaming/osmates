import Foundation
import OSMatesDomain

// The app's hangs as MetricKit delivers them, read only while the crash switch is on (ADR-0126 point 5).
public protocol HangReports: Sendable {
    func start() -> AsyncStream<HangReading>
    func stop()
}

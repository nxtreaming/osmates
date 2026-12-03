import Foundation
import OSMatesApplication
import OSMatesDomain

// The Mac's thermal state from ProcessInfo, read at once and again at each thermalStateDidChangeNotification
// (ADR-0170). `read` and `center` stand in for ProcessInfo's in tests.
public final class ProcessInfoThermalState: HostThermalState, @unchecked Sendable {
    public let levels: AsyncStream<ThermalLevel>
    private let continuation: AsyncStream<ThermalLevel>.Continuation
    private let center: NotificationCenter
    private let observer: any NSObjectProtocol

    public init(
        center: NotificationCenter = .default,
        read: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) {
        let (levels, continuation) = AsyncStream.makeStream(of: ThermalLevel.self, bufferingPolicy: .bufferingNewest(8))
        (self.levels, self.continuation, self.center) = (levels, continuation, center)
        continuation.yield(Self.level(of: read()))
        observer = center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) {
            _ in continuation.yield(Self.level(of: read()))
        }
    }

    deinit {
        center.removeObserver(observer)
        continuation.finish()
    }

    static func level(of state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .serious
        }
    }
}

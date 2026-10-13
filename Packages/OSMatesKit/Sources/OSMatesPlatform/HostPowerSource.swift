import Dispatch
import Foundation
import IOKit.ps
import OSMatesDomain
import Synchronization
import notify
import os

// The Mac's internal battery, from IOKit's power sources (ADR-0050). Each read asks powerd, so never on a vCPU thread.
public final class HostPowerSource: Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "platform")

    private struct Registration {
        var token: Int32
        var handler: @Sendable () -> Void
    }

    private let queue = DispatchQueue(label: "com.osmates.OSMates.power")
    private let registration = Mutex<Registration?>(nil)

    public init() {}

    public func battery() -> HostBattery? {
        guard let information = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(information)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        return Self.battery(
            in: sources.compactMap {
                IOPSGetPowerSourceDescription(information, $0)?.takeUnretainedValue() as? [String: Any]
            })
    }

    // The first internal battery; a UPS is not one.
    static func battery(in descriptions: [[String: Any]]) -> HostBattery? {
        guard let battery = descriptions.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType })
        else { return nil }
        let current = battery[kIOPSCurrentCapacityKey] as? Int ?? 0
        let maximum = battery[kIOPSMaxCapacityKey] as? Int ?? 0
        let isOnExternalPower = battery[kIOPSPowerSourceStateKey] as? String != kIOPSBatteryPowerValue
        let isCharging = battery[kIOPSIsChargingKey] as? Bool ?? false
        // macOS gives -1 while it calculates.
        func minutes(_ key: String) -> Duration? {
            (battery[key] as? Int).flatMap { $0 > 0 ? .seconds($0 * 60) : nil }
        }
        return HostBattery(
            isPresent: battery[kIOPSIsPresentKey] as? Bool ?? true, isOnExternalPower: isOnExternalPower,
            isCharging: isCharging, charge: min(max(maximum > 0 ? current * 100 / maximum : current, 0), 100),
            timeToEmpty: isOnExternalPower ? nil : minutes(kIOPSTimeToEmptyKey),
            timeToFull: isCharging ? minutes(kIOPSTimeToFullChargeKey) : nil)
    }

    // Calls `handler` on a queue of its own, once now and whenever any power source may have changed, as the narrower
    // notifications do not promise a change of charging; nil stops the calls once one in progress has ended. Not from
    // within a handler, which it would wait for.
    public func onChange(_ handler: (@Sendable () -> Void)?) {
        if let previous = registration.withLock({ $0.take() }) {
            notify_cancel(previous.token)
        }
        queue.sync {}
        guard let handler else { return }
        var token: Int32 = 0
        let status = notify_register_dispatch(kIOPSNotifyAnyPowerSource, &token, queue) { [weak self] _ in
            self?.registration.withLock { $0?.handler }?()
        }
        guard status == NOTIFY_STATUS_OK else {
            Self.logger.error("Cannot follow the Mac's power sources: notify(3) status \(status, privacy: .public)")
            return
        }
        registration.withLock { $0 = Registration(token: token, handler: handler) }
        queue.async(execute: handler)
    }
}

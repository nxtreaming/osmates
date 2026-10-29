import Dispatch
import IOKit.pwr_mgt
import OSMatesApplication
import Synchronization
import os

// The Mac's sleep and full wake through IORegisterForSystemPower, on a queue of its own (ADR-0109). macOS sends nothing
// for a dark wake. The connection, the port and the notifier are set in init and freed in deinit; IOKit calls back on
// `queue` only, into a receiver that lives until then.
public final class SystemSleepNotices: HostSleep, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "platform")
    // IOMessage.h's values: Swift does not import iokit_common_msg.
    static let canSystemSleep: UInt32 = 0xE000_0270
    static let systemWillSleep: UInt32 = 0xE000_0280
    static let systemHasPoweredOn: UInt32 = 0xE000_0300

    public let events: AsyncStream<HostSleepEvent>
    private let continuation: AsyncStream<HostSleepEvent>.Continuation
    private let queue = DispatchQueue(label: "com.osmates.OSMates.sleep", qos: .userInitiated)
    private let receiver: Unmanaged<Receiver>
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let rootPort: io_connect_t

    // One answer to one notice.
    private final class Answer: Sendable {
        private let allow: @Sendable () -> Void
        private let isGiven = Mutex(false)

        init(_ allow: @escaping @Sendable () -> Void) {
            self.allow = allow
        }

        func give() {
            let isFirst = isGiven.withLock { isGiven in
                defer { isGiven = true }
                return !isGiven
            }
            if isFirst {
                allow()
            }
        }
    }

    // `allow` answers a notice by its ID; it is set before IOKit calls back.
    final class Receiver: @unchecked Sendable {
        let continuation: AsyncStream<HostSleepEvent>.Continuation
        var allow: @Sendable (Int) -> Void = { _ in }

        init(_ continuation: AsyncStream<HostSleepEvent>.Continuation) {
            self.continuation = continuation
        }

        func receive(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
            let notification = Int(bitPattern: argument)
            switch message {
            case SystemSleepNotices.canSystemSleep:
                allow(notification)
            case SystemSleepNotices.systemWillSleep:
                let answer = Answer { [allow] in allow(notification) }
                let ready: @Sendable () -> Void = { answer.give() }
                if case .terminated = continuation.yield(.willSleep(ready: ready)) {
                    ready()
                }
            case SystemSleepNotices.systemHasPoweredOn:
                continuation.yield(.awake)
            default:
                break
            }
        }
    }

    public init() {
        let (events, continuation) = AsyncStream.makeStream(of: HostSleepEvent.self)
        let receiver = Receiver(continuation)
        let retained = Unmanaged.passRetained(receiver)
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let rootPort = IORegisterForSystemPower(
            retained.toOpaque(), &port,
            { refcon, _, message, argument in
                guard let refcon else { return }
                Unmanaged<Receiver>.fromOpaque(refcon).takeUnretainedValue().receive(message, argument)
            }, &notifier)
        receiver.allow = { IOAllowPowerChange(rootPort, $0) }
        (self.events, self.continuation, self.receiver) = (events, continuation, retained)
        (self.rootPort, notificationPort, self.notifier) = (rootPort, port, notifier)
        guard rootPort != 0, let port else {
            Self.logger.error("Cannot follow the Mac's sleep: IORegisterForSystemPower failed")
            continuation.finish()
            return
        }
        IONotificationPortSetDispatchQueue(port, queue)
    }

    deinit {
        if notifier != 0 {
            IODeregisterForSystemPower(&notifier)
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
        }
        if let notificationPort {
            IONotificationPortDestroy(notificationPort)
        }
        // A call under way ends before its receiver goes.
        queue.sync {}
        continuation.finish()
        receiver.release()
    }

    public var isRegistered: Bool {
        rootPort != 0
    }
}

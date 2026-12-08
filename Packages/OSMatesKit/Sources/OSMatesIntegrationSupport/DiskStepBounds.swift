import Foundation

// The longest write a disk step's windows may hold on the guest's clock, in milliseconds (ADR-0053 point 10): the
// step's own window runs from a mark just before it to its return and the load's next pass, and a step that deletes
// has a second one, from there until the trash has removed what it left.
public struct DiskStepBounds: Hashable, Sendable {
    public var step: Int
    public var target: Int?
    public var trash: Int?

    public init(step: Int, target: Int? = nil, trash: Int? = nil) {
        self.step = step
        self.target = target
        self.trash = trash
    }

    // What a hold causes, and a delete up to its return.
    public static let held = DiskStepBounds(step: 1000)
    // A copy's guest booting beside the machine slows the whole Mac's syncs, shared blocks or not.
    public static let booting = DiskStepBounds(step: 10_000, target: 2000)

    // A trash runs for up to minutes, and under the load the image's own syncs take a second or more 9 to 16 times a
    // minute with or without it; IntegrationTests.HostStorage holds the trash itself to a second.
    public static let whileTheTrashRemoves = 10_000

    public var deleting: DiskStepBounds {
        DiskStepBounds(step: step, target: target, trash: Self.whileTheTrashRemoves)
    }

    public struct Window: Hashable, Sendable {
        public var name: String
        // On the guest's counter or clock, in seconds.
        public var span: ClosedRange<Double>
        public var bound: Int
        public var target: Int?

        public var limits: String {
            target.map { "bound \(bound) ms, target \($0) ms" } ?? "bound \(bound) ms"
        }

        public func longest(of writes: [GuestWrite]) -> GuestWrite? {
            writes.filter { span.contains($0.at) }.max { $0.took < $1.took }
        }
    }

    // `pass` is where the load's first pass after the step's return ended and `emptied` where the trash had removed
    // what the step left; a trash empty by the pass lies in the step's window.
    public func windows(mark: Double, pass: Double, emptied: Double? = nil) -> [Window] {
        var windows = [Window(name: "the step", span: mark...max(mark, pass), bound: step, target: target)]
        if let trash, let emptied, emptied > pass {
            windows.append(Window(name: "the trash", span: pass.nextUp...emptied, bound: trash))
        }
        return windows
    }
}

// A write a guest's load timed, in milliseconds, and where it ended on the guest's counter or clock, in seconds.
public struct GuestWrite: Hashable, Sendable {
    public var took: Int
    public var at: Double

    public init(took: Int, at: Double) {
        self.took = took
        self.at = at
    }
}

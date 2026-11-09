import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

@MainActor
@Observable
public final class DockTileModel {
    public struct Source: Sendable {
        public var countedFrame: @Sendable () async -> FrameID?
        // Nil while the machine holds its guest, which it may not have reported yet.
        public var picture: @Sendable (_ maxPixelSize: Int) async throws -> Screenshot?

        public init(
            countedFrame: @escaping @Sendable () async -> FrameID?,
            picture: @escaping @Sendable (_ maxPixelSize: Int) async throws -> Screenshot?
        ) {
            self.countedFrame = countedFrame
            self.picture = picture
        }

        // A thumbnail's path, which starts no display stream (ADR-0047 point 7).
        public init(runner: VirtualMachineRunner) {
            self.init(
                countedFrame: { await runner.countedFrame() },
                picture: { try await runner.tileScreenshot(maxPixelSize: $0) })
        }
    }

    public struct Timing: Sendable {
        public var interval: Duration
        public var clock: any Clock<Duration>

        public init(interval: Duration = .seconds(1), clock: any Clock<Duration> = ContinuousClock()) {
            self.interval = interval
            self.clock = clock
        }
    }

    // The Dock's largest tile, 128 points, on a Retina screen.
    public static let pixelSize = 256

    public private(set) var screen: Screenshot?

    @ObservationIgnored private var shownFrame: FrameID?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let timing: Timing

    public init(source: Source, timing: Timing = Timing()) {
        self.source = source
        self.timing = timing
    }

    private enum Look {
        case screen, lastScreen, appIcon
    }

    public func follow(_ reports: AsyncStream<MachineReport>) async {
        for await report in reports {
            show(report)
        }
        show(nil)
    }

    // Nil once the machine has stopped.
    public func show(_ report: MachineReport?) {
        show(report.map(Self.look(at:)) ?? .appIcon)
    }

    // A snapshot holds the guest as a pause does, and a suspend saves it before the machine ends.
    private static func look(at report: MachineReport) -> Look {
        guard report.display != nil else { return .appIcon }
        switch report.state {
        case .running where !report.isTakingSnapshot && !report.isSuspending: return .screen
        case .running, .paused, .stopping: return .lastScreen
        case .starting, .stopped, .failed, .suspended, .offline: return .appIcon
        }
    }

    private func show(_ look: Look) {
        if look == .screen {
            if refreshing == nil {
                refreshing = Task { [weak self] in await self?.refresh() }
            }
            return
        }
        refreshing?.cancel()
        refreshing = nil
        if look == .appIcon {
            screen = nil
            shownFrame = nil
        }
    }

    private func refresh() async {
        while !Task.isCancelled {
            await update()
            try? await timing.clock.sleep(for: timing.interval)
        }
    }

    // The frame is read before the picture, so a change between the two is taken at the next look.
    private func update() async {
        let frame = await source.countedFrame()
        guard !Task.isCancelled, frame == nil || frame != shownFrame,
            let taken = try? await source.picture(Self.pixelSize), !Task.isCancelled
        else { return }
        shownFrame = frame
        if taken.png != screen?.png {
            screen = taken
        }
    }
}

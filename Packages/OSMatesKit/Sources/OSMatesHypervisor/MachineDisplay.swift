import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesScanout
import Synchronization
import UniformTypeIdentifiers
import os

// A framebuffer an OS driver presents to, beside the ramfb.
protocol PresentedDisplay: AnyObject, Sendable {
    // Nil while nothing is set up to be shown.
    func image() -> CGImage?
    // The same, without the guest's cursor unless `cursor`, for the window while the Mac's pointer wears it
    // (ADR-0226).
    func image(cursor: Bool) -> CGImage?
    var size: (width: Int, height: Int)? { get }
    // Whether the guest drew on the scanout since its driver set it up.
    var isDrawn: Bool { get }
    // The size when the guest drew on the scanout, read in one look: a new scanout can come between two.
    var drawnSize: (width: Int, height: Int)? { get }
    // Counts the driver's presents and cursor moves.
    var frameCount: Int { get }
    // Counts the presents alone, which change a frame without the cursor.
    var pictureCount: Int { get }
    // What it shows now, for a screenshot, a video or a view; an accelerated GPU's from its renderer.
    func read() async -> CGImage?
    // The same for a thumbnail, at most `maxPixelSize` on its long side or larger: an accelerated GPU's renderer draws
    // it that small before reading it.
    func read(maxPixelSize: Int) async -> CGImage?
    // An accelerated GPU's scanout, which the window presents through Metal; nil for a framebuffer the host has.
    var scanoutSource: (any ScanoutSource)? { get }
}

extension PresentedDisplay {
    func image(cursor: Bool) -> CGImage? { image() }
    func read() async -> CGImage? { image() }
    func read(maxPixelSize: Int) async -> CGImage? { await read() }
    var scanoutSource: (any ScanoutSource)? { nil }
    var pictureCount: Int { frameCount }
}

extension VirtioGPU: PresentedDisplay {}

// What a machine's window and screenshots show. A machine has two framebuffers, as on QEMU's virt machine: the ramfb
// that the firmware, Windows' boot manager and Windows without a display driver draw on, and the virtio GPU's
// scanout that an OS driver presents to (ADR-0030). The one shown is the one whose guest software last set it up or
// presented to it; and the ramfb again when its contents change while the GPU's driver has presented nothing for a
// second, as when Windows stops with an error. While the driver replaces the scanout, for a new mode, until the guest
// draws on the new one, the GPU's last frame stays for up to a second (ADR-0044). The display is in one epoch while it
// shows one size, and a guest restart starts one too (ADR-0108). The GPU's first drawn frame in a boot is reported, then
// the ramfb shown for `fallbackDelay` as Windows' basic display, and the GPU drawn again after it (ADR-0114). A display
// after the first has no ramfb: it shows its scanout once the guest's driver sets it up, and nothing before (ADR-0188).
final class MachineDisplay: Sendable {
    let ramfb: Ramfb?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let state: Mutex<State>
    // A frame the view has not drawn yet, which wakes it once.
    private let woken = Atomic(false)
    private let wake = Mutex<Callback?>(nil)
    private let sizeWatcher = Mutex<SizeWatcher?>(nil)
    // Whether a monitor is connected to the port, and whether the pointer reaches the guest through it: display 0's
    // always, another's once the guest agent reported the desktop's layout; and what its window follows of them
    // (ADR-0226).
    private let port: Mutex<Port>
    // Views and surfaces beside the window's view, each woken once per frame it has not taken; the count keeps the
    // GPU's thread off the lock while there are none (ADR-0249 point 7).
    private let watchers = Mutex(Watchers())
    private let watcherCount = Atomic(0)

    private struct Watchers {
        var next = 0
        var wakes: [Int: (wake: Callback, isWoken: Bool)] = [:]
    }

    // Held in a struct for the reason `Callback` is (ADR-0048).
    private struct SizeWatcher: Sendable {
        let run: @Sendable (_ width: Int, _ height: Int) -> Void
    }

    private struct Port: Sendable {
        var isConnected = true
        var access: DisplayPointerAccess
        var accessWatcher: (@Sendable (DisplayPointerAccess) -> Void)?
        var connectionWatcher: (@Sendable (Bool) -> Void)?
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    private struct State {
        // The GPU joins when the machine starts, which wires its interrupts.
        var gpu: (any PresentedDisplay)?
        var sizeChanged: (@Sendable (_ width: Int, _ height: Int) -> Void)?
        var showsGPU = false
        var presented: ContinuousClock.Instant?
        // When the heuristic last looked at the ramfb, and its changes then.
        var sampled: (time: ContinuousClock.Instant, changes: UInt64)?
        // The ramfb's pixels, which no driver announces changes to, as last compared.
        var ramfbFrame = FrameChange()
        var compared: ContinuousClock.Instant?
        var ramfbChanges: UInt64 = 0
        // The GPU's last drawn frame and size, and since when its scanout is gone or not drawn on.
        var lastImage: CGImage?
        var lastSize: (width: Int, height: Int)?
        var lostScanout: ContinuousClock.Instant?
        var reportedSize: (width: Int, height: Int)?
        // Guest pixels per point of the window.
        var scale: Int
        // The epoch, the size its decisions show, and how many epochs started after the first.
        var epoch: DisplayEpoch
        var noted: (width: Int, height: Int)?
        var epochStarts: UInt64 = 0
        // The GPU drew in this boot, since when the ramfb shows, and the source last reported (ADR-0114).
        var drewThisBoot = false
        var firmwareSince: ContinuousClock.Instant?
        var reported: DisplaySource?
    }

    private enum Source {
        case ramfb
        // The GPU's scanout, which the guest drew on.
        case drawnScanout
        // The GPU's last drawn frame, while its driver replaces the scanout.
        case lastFrame
        // A scanout the guest has not drawn on, or the GPU's while the ramfb has no mode.
        case scanout
        // Nothing yet: the machine's own size stands in.
        case nothing

        var isGPU: Bool {
            switch self {
            case .drawnScanout, .lastFrame, .scanout: true
            case .ramfb, .nothing: false
            }
        }
    }

    private struct Decision {
        var source: Source
        var width: Int
        var height: Int
        var isResizing: Bool
        var epoch: DisplayEpoch
    }

    struct Shown: Equatable {
        var frame: FrameID
        var width: Int
        var height: Int
        var isResizing: Bool
        var isGPU = false
    }

    // How often the ramfb is sampled while the GPU is shown, and how long the GPU must have been quiet.
    static let sampleInterval = Duration.milliseconds(500)
    static let quietInterval = Duration.seconds(1)
    // How long the ramfb shows before it is reported as a fall back.
    static let fallbackDelay = Duration.seconds(2)
    // How often the ramfb's pixels are compared at most, and waits look at the frame count.
    static let frameInterval = Duration.milliseconds(10)

    init(
        ramfb: Ramfb?, scale: Int = 1, epoch: DisplayEpoch = .random(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.ramfb = ramfb
        self.now = now
        state = Mutex(State(scale: scale, epoch: epoch))
        port = Mutex(Port(access: ramfb != nil ? .takes : .waitsForAgent))
        ramfb?.onConfigure { [weak self] in
            guard let self else { return }
            let mode = self.ramfb?.mode
            state.withLock { state in
                state.showsGPU = false
                // Only the firmware sets the ramfb up, which starts its display over: no fall back.
                Self.forgetBoot(&state)
                if let mode {
                    Self.note((mode.width, mode.height), in: &state)
                }
            }
        }
    }

    // `sizeChanged` gets each size of the engine's display rule the GPU's scanout takes, once.
    func attach(
        _ gpu: any PresentedDisplay, sizeChanged: (@Sendable (_ width: Int, _ height: Int) -> Void)? = nil
    ) {
        state.withLock { state in
            state.gpu = gpu
            state.sizeChanged = sizeChanged
        }
    }

    var scale: Int {
        get { state.withLock { $0.scale } }
        set { state.withLock { $0.scale = newValue } }
    }

    // What the window of a display after the first follows: each new size of the engine's display rule the GPU's
    // scanout takes, the first when the guest sets it up, and at once the size it has; on the GPU's thread (ADR-0188).
    func watchSize(_ handler: (@Sendable (_ width: Int, _ height: Int) -> Void)?) {
        sizeWatcher.withLock { $0 = handler.map(SizeWatcher.init) }
        guard let handler, let size = state.withLock({ $0.reportedSize }),
            DisplaySpec.engineLargest.contains(width: size.width, height: size.height)
        else { return }
        handler(size.width, size.height)
    }

    var pointerAccess: DisplayPointerAccess {
        port.withLock { $0.access }
    }

    var takesPointer: Bool {
        pointerAccess == .takes
    }

    func setPointerAccess(_ access: DisplayPointerAccess) {
        let watcher = port.withLock { port -> (@Sendable (DisplayPointerAccess) -> Void)? in
            guard port.access != access else { return nil }
            port.access = access
            return port.accessWatcher
        }
        watcher?(access)
    }

    // `handler` gets each change, on the caller's thread, and at once what it is now.
    func watchPointerAccess(_ handler: (@Sendable (DisplayPointerAccess) -> Void)?) {
        let access = port.withLock { port in
            port.accessWatcher = handler
            return port.access
        }
        handler?(access)
    }

    var isConnected: Bool {
        port.withLock { $0.isConnected }
    }

    // A port forgets the sizes the guest showed it at when its monitor comes or goes, so that its window opens when
    // the guest sets it up after the connection, as at the first, whether or not it draws on it yet. X.Org may set a
    // leaving output up once more on a resized root before it turns it off.
    func setConnected(_ connected: Bool) {
        let (changed, watcher) = port.withLock { port -> (Bool, (@Sendable (Bool) -> Void)?) in
            guard port.isConnected != connected else { return (false, nil) }
            port.isConnected = connected
            return (true, port.connectionWatcher)
        }
        guard changed else { return }
        state.withLock { state in
            state.reportedSize = nil
            state.lastSize = nil
        }
        watcher?(connected)
    }

    func watchConnection(_ handler: (@Sendable (Bool) -> Void)?) {
        let connected = port.withLock { port in
            port.connectionWatcher = handler
            return port.isConnected
        }
        handler?(connected)
    }

    // MARK: - Saved state (ADR-0064)

    // Which framebuffer it shows, the ramfb's mode and the scale: the saved display wins over the machine's
    // configuration, which follows it.
    struct SavedState: Codable, Equatable, Sendable {
        var showsGPU: Bool
        var scale: Int
        var ramfb: Ramfb.Mode?
    }

    var saved: SavedState {
        let (showsGPU, scale) = state.withLock { ($0.showsGPU, $0.scale) }
        return SavedState(showsGPU: showsGPU, scale: scale, ramfb: ramfb?.mode)
    }

    func restore(_ saved: SavedState) throws {
        guard DisplaySpec.scales.contains(saved.scale) else {
            throw DeviceState.invalid("the display", "has a scale of \(saved.scale)")
        }
        if let ramfb {
            try ramfb.restore(saved.ramfb)
        } else if saved.ramfb != nil {
            throw DeviceState.invalid("the display", "has a firmware framebuffer, which only the first display has")
        }
        let drew = state.withLock { $0.gpu }?.isDrawn ?? false
        state.withLock { state in
            state.showsGPU = saved.showsGPU
            state.scale = saved.scale
            state.presented = saved.showsGPU ? now() : nil
            // What showed at the save was reported then.
            state.drewThisBoot = drew
            state.firmwareSince = nil
            state.reported = drew ? (saved.showsGPU ? .gpu : .firmware) : nil
        }
    }

    // A restored GPU's scanout, as the size it shows, once; the runner records it as it does a mode the guest sets.
    // Which framebuffer is shown stays as restored.
    func announceRestoredScanout() {
        guard let gpu = state.withLock({ $0.gpu }), let size = gpu.drawnSize ?? gpu.size else { return }
        takeSize(width: size.width, height: size.height, isDrawn: gpu.isDrawn)
    }

    // `handler` runs once per wake, on the GPU's thread, for each new frame or cursor move after the view took the last.
    func onChange(_ handler: (@Sendable () -> Void)?) {
        wake.withLock { $0 = handler.map(Callback.init) }
    }

    func changed() {
        if !woken.exchange(true, ordering: .acquiringAndReleasing) {
            wake.withLock { $0 }?.run()
        }
        guard watcherCount.load(ordering: .acquiring) > 0 else { return }
        let due = watchers.withLock { watchers in
            var due: [Callback] = []
            for (token, watcher) in watchers.wakes where !watcher.isWoken {
                watchers.wakes[token]?.isWoken = true
                due.append(watcher.wake)
            }
            return due
        }
        for wake in due {
            wake.run()
        }
    }

    // Whether a frame came since the last call.
    func takeWake() -> Bool {
        woken.exchange(false, ordering: .acquiringAndReleasing)
    }

    // A watcher beside the window's view, woken as the window's view is; its token takes its wakes.
    func addWatcher(_ handler: @escaping @Sendable () -> Void) -> Int {
        let token = watchers.withLock { watchers in
            let token = watchers.next
            watchers.next += 1
            watchers.wakes[token] = (Callback(run: handler), false)
            return token
        }
        watcherCount.add(1, ordering: .releasing)
        return token
    }

    func removeWatcher(_ token: Int) {
        let removed = watchers.withLock { $0.wakes.removeValue(forKey: token) != nil }
        if removed {
            watcherCount.subtract(1, ordering: .releasing)
        }
    }

    func takeWake(of watcher: Int) -> Bool {
        watchers.withLock { watchers in
            guard watchers.wakes[watcher]?.isWoken == true else { return false }
            watchers.wakes[watcher]?.isWoken = false
            return true
        }
    }

    // The GPU's driver set a scanout of this size or flushed to it. The size is shown once the guest drew on it, or at
    // once when the GPU has shown nothing before.
    func gpuPresented(width: Int, height: Int, isDrawn: Bool) {
        let time = now()
        takeSize(width: width, height: height, isDrawn: isDrawn) { state in
            state.showsGPU = true
            state.presented = time
            if isDrawn {
                state.drewThisBoot = true
            }
        }
    }

    // `change` goes in the same hold as the size.
    private func takeSize(width: Int, height: Int, isDrawn: Bool, along change: (inout State) -> Void = { _ in }) {
        let (handler, isNew) = state.withLock { state -> ((@Sendable (Int, Int) -> Void)?, Bool) in
            change(&state)
            guard isDrawn || state.lastSize == nil else { return (nil, false) }
            state.lastSize = (width, height)
            state.lostScanout = nil
            if state.showsGPU {
                Self.note((width, height), in: &state)
            }
            let isNew = state.reportedSize.map { $0 != (width, height) } ?? true
            state.reportedSize = (width, height)
            return (state.sizeChanged, isNew)
        }
        guard isNew else { return }
        guard DisplaySpec.engineLargest.contains(width: width, height: height) else {
            Self.logger.fault("The guest's display driver shows \(width) x \(height), outside the display rule")
            return
        }
        handler?(width, height)
        sizeWatcher.withLock { $0 }?.run(width, height)
    }

    // The guest restarted inside the worker: its frames so far are of another run of it (ADR-0108).
    func guestRestarted() {
        state.withLock { state in
            state.epoch = state.epoch.next()
            state.epochStarts += 1
            state.noted = nil
            state.lastSize = nil
            state.lastImage = nil
            state.lostScanout = nil
            Self.forgetBoot(&state)
        }
    }

    private static func forgetBoot(_ state: inout State) {
        state.drewThisBoot = false
        state.firmwareSince = nil
        state.reported = nil
    }

    // The engine checks whoever reads the display, so the ramfb rule runs here alone: it keeps no frame and notes no
    // size, and epochs change only on reads. Nil until the GPU drew in this boot, and when nothing changed (ADR-0114).
    func checkSource() -> DisplaySource? {
        let time = now()
        let gpu = state.withLock { $0.gpu }
        let drawn = gpu?.drawnSize
        let scanout = gpu?.size
        return state.withLock { state in
            guard state.drewThisBoot else { return nil }
            sampleRamfb(&state, at: time)
            guard state.showsGPU, drawn != nil || scanout != nil else {
                let since = state.firmwareSince ?? time
                state.firmwareSince = since
                guard time - since >= Self.fallbackDelay, state.reported != .firmware else { return nil }
                state.reported = .firmware
                return .firmware
            }
            state.firmwareSince = nil
            guard state.reported != .gpu, drawn != nil else { return nil }
            state.reported = .gpu
            return .gpu
        }
    }

    // Another size than the last noted starts an epoch, whether a read decides it or the guest shows it between reads.
    private static func note(_ size: (width: Int, height: Int), in state: inout State) {
        if let noted = state.noted, noted != size {
            state.epoch = state.epoch.next()
            state.epochStarts += 1
        }
        state.noted = size
    }

    // One hold, so a frame never names an epoch newer than its pixels; the GPU is read first as it calls in locked.
    private func decide(standIn: (width: Int, height: Int)? = nil) -> Decision? {
        let time = now()
        let gpu = state.withLock { $0.gpu }
        let drawn = gpu?.drawnSize
        let scanout = gpu?.size
        let ramfbSize = ramfb?.mode.map { (width: $0.width, height: $0.height) }
        return state.withLock { state in
            sampleRamfb(&state, at: time)
            let choice: (source: Source, size: (width: Int, height: Int), isResizing: Bool)?
            if !state.showsGPU {
                choice = ramfbSize.map { (.ramfb, $0, false) } ?? scanout.map { (.scanout, $0, false) }
            } else if let drawn {
                state.lostScanout = nil
                choice = (.drawnScanout, drawn, false)
            } else if keepsLastFrame(&state, at: time), let last = state.lastSize {
                // At the same size only a kept frame of it is worth more than the new scanout.
                let isResizing = scanout.map { $0 != last } ?? true
                let isKept = state.lastImage.map { $0.width == last.width && $0.height == last.height } ?? false
                choice = isResizing || isKept ? (.lastFrame, last, isResizing) : (.scanout, last, false)
            } else {
                choice = scanout.map { (.scanout, $0, false) } ?? ramfbSize.map { (.ramfb, $0, false) }
            }
            guard let shown = choice ?? standIn.map({ (.nothing, $0, false) }) else { return nil }
            Self.note(shown.size, in: &state)
            return Decision(
                source: shown.source, width: shown.size.width, height: shown.size.height,
                isResizing: shown.isResizing, epoch: state.epoch)
        }
    }

    // While the GPU is shown, a change of the ramfb's pixels after the GPU was quiet shows the ramfb again.
    private func sampleRamfb(_ state: inout State, at time: ContinuousClock.Instant) {
        guard state.showsGPU, state.sampled.map({ time - $0.time >= Self.sampleInterval }) ?? true else { return }
        compareRamfb(&state, at: time)
        let quiet = state.presented.map { time - $0 >= Self.quietInterval } ?? true
        if let sampled = state.sampled, sampled.changes != state.ramfbChanges, quiet {
            state.showsGPU = false
        }
        state.sampled = (time, state.ramfbChanges)
    }

    private func compareRamfb(_ state: inout State, at time: ContinuousClock.Instant) {
        guard state.compared.map({ time - $0 >= Self.frameInterval }) ?? true else { return }
        state.compared = time
        if ramfb?.withPixels({ state.ramfbFrame.update($0) }) == true {
            state.ramfbChanges += 1
        }
    }

    // Whether the GPU's last drawn frame stands in for a scanout the driver is replacing.
    private func keepsLastFrame(_ state: inout State, at time: ContinuousClock.Instant) -> Bool {
        let since = state.lostScanout ?? time
        state.lostScanout = since
        return time - since < Self.quietInterval
    }

    private func image(of source: Source, cursor: Bool = true) -> CGImage? {
        switch source {
        case .ramfb:
            return ramfb?.image()
        case .drawnScanout:
            let gpu = state.withLock { $0.gpu }
            guard let image = gpu?.image(cursor: cursor) else { return nil }
            state.withLock { state in
                state.lastImage = image
                state.lostScanout = nil
            }
            return image
        case .scanout:
            return state.withLock { $0.gpu }?.image(cursor: cursor)
        case .lastFrame:
            return state.withLock { $0.lastImage }
        case .nothing:
            return nil
        }
    }

    // As `image(of:)`, with an accelerated GPU's scanout read from its renderer.
    private func read(_ source: Source) async -> CGImage? {
        switch source {
        case .drawnScanout:
            let gpu = state.withLock { $0.gpu }
            guard let image = await gpu?.read() else { return nil }
            state.withLock { state in
                state.lastImage = image
                state.lostScanout = nil
            }
            return image
        case .scanout:
            let gpu = state.withLock { $0.gpu }
            return await gpu?.read()
        case .ramfb, .lastFrame, .nothing:
            return image(of: source)
        }
    }

    // What the window draws: the decided source's image, or else, for drawing only, the GPU's or the ramfb's; with
    // the guest's cursor unless the Mac's pointer wears it (ADR-0226).
    func image(cursor: Bool = true) -> CGImage? {
        if let decision = decide(), let image = image(of: decision.source, cursor: cursor) {
            return image
        }
        return state.withLock { $0.gpu }?.image(cursor: cursor) ?? ramfb?.image()
    }

    // The same, with an accelerated GPU's scanout read from its renderer: for thumbnails, videos and views.
    func readImage() async -> CGImage? {
        if let decision = decide(), let image = await read(decision.source) {
            return image
        }
        let gpu = state.withLock { $0.gpu }
        if let image = await gpu?.read() {
            return image
        }
        return ramfb?.image()
    }

    // What the window draws: an image of the ramfb or of a framebuffer the host has, or an accelerated GPU's scanout,
    // which its presenter draws, and not live while its driver replaces it, as the layer keeps the last frame.
    enum WindowSource {
        case image
        case scanout(any ScanoutSource, isLive: Bool)
    }

    var windowSource: WindowSource {
        guard let source = state.withLock({ $0.gpu })?.scanoutSource, let decision = decide(), decision.source.isGPU
        else { return .image }
        return .scanout(source, isLive: decision.source != .lastFrame)
    }

    // The size of what it shows, in the guest's pixels.
    var size: (width: Int, height: Int)? {
        decide().map { ($0.width, $0.height) }
    }

    // The size a recording's video keeps: the guest's mode while its GPU's scanout shows, within the engine's sizes;
    // while the firmware's ramfb or nothing shows, the machine's display, which the desktop comes back to (ADR-0101
    // point 13).
    func videoSize(of spec: DisplaySpec) -> (width: Int, height: Int) {
        guard let shown = shownFramebuffer, shown.isGPU else { return (spec.width, spec.height) }
        let limits = DisplaySpec.engineLargest
        let width = min(shown.width, limits.widths.upperBound)
        let height = min(shown.height, limits.heights.upperBound)
        guard let pixels = limits.pixels, width * height > pixels else { return (width, height) }
        // Past the framebuffer's pixels the video keeps the shape, in even sides an encoder takes.
        let scale = (Double(pixels) / Double(width * height)).squareRoot()
        return (Int(Double(width) * scale) & ~1, Int(Double(height) * scale) & ~1)
    }

    // The size of what it shows, and whether that is the GPU's scanout.
    var shownFramebuffer: (width: Int, height: Int, isGPU: Bool)? {
        decide().map { ($0.width, $0.height, $0.source.isGPU) }
    }

    // Every change to what the display shows: the GPU's frames and its cursor's moves, or without `cursor` its frames
    // alone, changes to the ramfb's pixels, and each epoch's start.
    private func number(cursor: Bool = true) -> UInt64 {
        let time = now()
        let (gpu, ramfbChanges, epochStarts) = state.withLock { state in
            compareRamfb(&state, at: time)
            return (state.gpu, state.ramfbChanges, state.epochStarts)
        }
        let frames = cursor ? gpu?.frameCount : gpu?.pictureCount
        return UInt64(frames ?? 0) + ramfbChanges + epochStarts
    }

    var frame: FrameID {
        let epoch = decide()?.epoch ?? state.withLock { $0.epoch }
        return FrameID(epoch: epoch, number: number())
    }

    // What changes with a frame that leaves the guest's cursor out; its numbers are not `frame`'s.
    var frameWithoutCursor: FrameID {
        let epoch = decide()?.epoch ?? state.withLock { $0.epoch }
        return FrameID(epoch: epoch, number: number(cursor: false))
    }

    // The machine's size stands in while nothing shows.
    func current(fallback: (width: Int, height: Int)) -> Shown {
        let decision = decide(standIn: fallback)
        let epoch = decision?.epoch ?? state.withLock { $0.epoch }
        return Shown(
            frame: FrameID(epoch: epoch, number: number()), width: decision?.width ?? fallback.width,
            height: decision?.height ?? fallback.height, isResizing: decision?.isResizing ?? false,
            isGPU: decision?.source.isGPU ?? false)
    }

    // The frame is read between the decision and the image, so an image never names a later frame (ADR-0108).
    func capture() async -> (png: Data, width: Int, height: Int, frame: FrameID)? {
        var decision = decide()
        let deadline = ContinuousClock.now + Self.quietInterval
        while decision?.isResizing == true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: Self.frameInterval)
            decision = decide()
        }
        for _ in 0..<2 {
            guard let decided = decision else { return nil }
            let frame = FrameID(epoch: decided.epoch, number: number())
            if let image = await read(decided.source), image.width == decided.width, image.height == decided.height,
                let png = Self.png(image)
            {
                return (png, image.width, image.height, frame)
            }
            decision = decide()
        }
        return nil
    }

    // Returns the display once the condition holds or the time is up, and whether it held.
    func wait(for condition: DisplayCondition, timeout: Duration, fallback: (width: Int, height: Int)) async throws
        -> (shown: Shown, isSatisfied: Bool)
    {
        let deadline = ContinuousClock.now + timeout
        var last = current(fallback: fallback).frame
        var changed = ContinuousClock.now
        while true {
            let shown = current(fallback: fallback)
            let time = ContinuousClock.now
            if shown.frame != last {
                last = shown.frame
                changed = time
            }
            switch condition {
            case .changed(let since) where shown.frame.changed(since: since):
                return (shown, true)
            case .stable(let quiet) where time - changed >= quiet:
                return (shown, true)
            default:
                break
            }
            if time >= deadline {
                return (shown, false)
            }
            try await Task.sleep(for: Self.frameInterval)
        }
    }

    // With a size, the image scaled down to at most that many pixels on its long side, for a thumbnail (ADR-0047).
    func png(maxPixelSize: Int? = nil) -> (data: Data, width: Int, height: Int)? {
        image().flatMap { Self.encoded($0, maxPixelSize: maxPixelSize) }
    }

    // The same, with an accelerated GPU's scanout read from its renderer; a thumbnail's drawn at most twice its size
    // there first, so a 256-pixel Dock tile does not read a whole 5K frame on the renderer's thread, which the guest's
    // drawing waits behind, and the rest scaled here.
    func readPNG(maxPixelSize: Int? = nil) async -> (data: Data, width: Int, height: Int)? {
        guard let maxPixelSize else { return await readImage().flatMap { Self.encoded($0, maxPixelSize: nil) } }
        return await readImage(fitting: maxPixelSize * 2).flatMap { Self.encoded($0, maxPixelSize: maxPixelSize) }
    }

    // A smaller picture stands for no last frame.
    private func readImage(fitting maxPixelSize: Int) async -> CGImage? {
        switch decide()?.source {
        case .drawnScanout?, .scanout?:
            let gpu = state.withLock { $0.gpu }
            if let image = await gpu?.read(maxPixelSize: maxPixelSize) {
                return image
            }
        case .ramfb?, .lastFrame?, .nothing?, nil:
            break
        }
        return await readImage()
    }

    private static func encoded(_ shown: CGImage, maxPixelSize: Int?) -> (data: Data, width: Int, height: Int)? {
        guard let image = maxPixelSize.map({ scaled(shown, to: $0) }) ?? shown, let data = png(image) else {
            return nil
        }
        return (data, image.width, image.height)
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func scaled(_ image: CGImage, to maxPixelSize: Int) -> CGImage? {
        let (width, height) = MachineThumbnail.fitted(
            width: image.width, height: image.height, maxPixelSize: maxPixelSize)
        guard width != image.width || height != image.height else { return image }
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

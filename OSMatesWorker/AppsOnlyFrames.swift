import Foundation
import IOSurface
import OSMatesHypervisor
import OSMatesPresentation
import OSMatesSeamlessWire

// The display's frames for the hosts of app windows (ADR-0249 point 7): each host is a reader of the display's
// surfaces, gets each surface once a slot, then the frames AppsOnlyFrameHolds hands it, and releases a frame once a
// newer one is drawn.
@MainActor
final class AppsOnlyFrames {
    typealias Host = AppsOnlyState.Host

    private struct Reader {
        var id: Int
        var surfaces: [Int: IOSurface] = [:]
    }

    private let surfaces: any DisplaySurfaces
    private var readers: [Host: Reader] = [:]
    private var holds = AppsOnlyFrameHolds<Host>()
    // The frame each slot was last filled with, which a host's release names.
    private var handed: [Int: DisplaySurfaceFrame] = [:]
    private var isRunning = false
    var send: (Host, WorkerMessage, IOSurface?) -> Void = { _, _, _ in }
    // The size of each frame, which is the display's as the hosts show it.
    var shown: (_ width: Int, _ height: Int) -> Void = { _, _ in }
    #if DEBUG
        // Each frame as the hosts get it, with the hosts that still hold an older one and get this one not.
        var appsOnlyCheckFrame: (DisplaySurfaceFrame, _ heldBy: Set<Host>) -> Void = { _, _ in }
    #endif

    init(surfaces: any DisplaySurfaces) {
        self.surfaces = surfaces
    }

    // A host that comes while frames go gets the one the display shows now, which no change may follow for a while.
    func add(_ host: Host) {
        guard readers[host] == nil else { return }
        readers[host] = Reader(id: surfaces.addReader())
        if isRunning {
            surfaces.start { [weak self] frame in self?.hand(frame) }
        }
    }

    func remove(_ host: Host) {
        holds.remove(host)
        guard let reader = readers.removeValue(forKey: host) else { return }
        surfaces.removeReader(reader.id)
    }

    // Frames go while an app window shows.
    func run(_ on: Bool) {
        guard on != isRunning else { return }
        isRunning = on
        if on {
            surfaces.start { [weak self] frame in self?.hand(frame) }
        } else {
            surfaces.stop()
        }
    }

    func stop() {
        run(false)
        for host in Array(readers.keys) {
            remove(host)
        }
        handed = [:]
    }

    // A host's GPU is done with a frame it no longer shows.
    func released(by host: Host, slot: Int, number: UInt64) {
        guard let reader = readers[host], holds.released(slot: slot, number: number, by: host),
            let frame = handed[slot], frame.number == number
        else { return }
        surfaces.release(frame, reader: reader.id)
    }

    private func hand(_ frame: DisplaySurfaceFrame) {
        shown(frame.width, frame.height)
        handed[frame.slot] = frame
        #if DEBUG
            var held: Set<Host> = []
            defer { appsOnlyCheckFrame(frame, held) }
        #endif
        for host in Array(readers.keys) {
            guard var reader = readers[host] else { continue }
            switch holds.frame(slot: frame.slot, number: frame.number, for: host, at: .now) {
            case .reset:
                #if DEBUG
                    held.insert(host)
                #endif
                surfaces.removeReader(reader.id)
                readers[host] = Reader(id: surfaces.addReader(), surfaces: reader.surfaces)
            case .skip:
                #if DEBUG
                    held.insert(host)
                #endif
                surfaces.release(frame, reader: reader.id)
            case .hand:
                if reader.surfaces[frame.slot] !== frame.surface {
                    reader.surfaces[frame.slot] = frame.surface
                    readers[host] = reader
                    send(host, .surface(slot: frame.slot, width: frame.width, height: frame.height), frame.surface)
                }
                send(host, .frame(slot: frame.slot, number: frame.number), nil)
            }
        }
    }
}

import Foundation
import IOSurface
import Metal

// The display's surfaces as the worker hands them over, and the frames in them (ADR-0249 point 7). The host keeps the
// newest frame, so that a window it shows, places or resizes draws at once from it, and answers `released` for every
// other one once the GPU is done with it.
@MainActor
final class SeamlessRenderer {
    struct Frame: Hashable {
        var slot: Int
        var number: UInt64
    }

    private let device: (any MTLDevice)?
    private let queue: (any MTLCommandQueue)?
    private var surfaces: [Int: (surface: IOSurface, texture: (any MTLTexture)?)] = [:]
    // The frames held, with the drawings of each the GPU has not finished.
    private var drawing: [Frame: Int] = [:]
    private var superseded: Set<Frame> = []
    private(set) var newest: Frame?
    private var drawings: [Int: [SeamlessContentView]] = [:]
    private var nextDrawing = 0
    var released: (Frame) -> Void = { _ in }
    // A drawing reached the screen, so a view that waited for a drawable can draw now.
    var presented: () -> Void = {}

    init(device: (any MTLDevice)?) {
        self.device = device
        queue = device?.makeCommandQueue()
    }

    // A new surface in `slot`: a frame of the one it replaces is done with.
    func replace(slot: Int, with surface: IOSurface) {
        surfaces[slot] = (surface, nil)
        if newest?.slot == slot {
            newest = nil
        }
        for frame in drawing.keys where frame.slot == slot {
            supersede(frame)
        }
    }

    // False when the frame cannot be drawn: released at once without its surface, and ignored when held already.
    func frame(_ frame: Frame) -> Bool {
        guard drawing[frame] == nil else { return false }
        guard surfaces[frame.slot] != nil else {
            released(frame)
            return false
        }
        drawing[frame] = 0
        let previous = newest
        newest = frame
        previous.map(supersede)
        return true
    }

    // One command buffer that blits the newest frame into every view that can take it; the views drawn.
    func draw(_ views: [SeamlessContentView]) -> [SeamlessContentView] {
        guard !views.isEmpty, let frame = newest, let texture = texture(of: frame.slot),
            let buffer = queue?.makeCommandBuffer()
        else { return [] }
        let drawn = views.filter { $0.encode(from: texture, into: buffer) }
        guard !drawn.isEmpty else { return [] }
        drawing[frame, default: 0] += 1
        nextDrawing += 1
        let number = nextDrawing
        drawings[number] = drawn
        buffer.addCompletedHandler { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.completed(number, frame) }
            }
        }
        buffer.commit()
        return drawn
    }

    private func completed(_ number: Int, _ frame: Frame) {
        for view in drawings.removeValue(forKey: number) ?? [] {
            view.presented()
        }
        drawing[frame]? -= 1
        releaseIfDone(frame)
        presented()
    }

    private func supersede(_ frame: Frame) {
        superseded.insert(frame)
        releaseIfDone(frame)
    }

    private func releaseIfDone(_ frame: Frame) {
        guard superseded.contains(frame), drawing[frame] == 0 else { return }
        superseded.remove(frame)
        drawing[frame] = nil
        released(frame)
    }

    private func texture(of slot: Int) -> (any MTLTexture)? {
        guard let entry = surfaces[slot] else { return nil }
        if let texture = entry.texture { return texture }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: entry.surface.width, height: entry.surface.height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        descriptor.storageMode = .shared
        let texture = device?.makeTexture(descriptor: descriptor, iosurface: entry.surface, plane: 0)
        surfaces[slot]?.texture = texture
        return texture
    }
}

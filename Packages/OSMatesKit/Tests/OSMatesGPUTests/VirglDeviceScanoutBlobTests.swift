import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGPU

// ADR-0193: a scanout of a blob in a linear layout, guest memory or host memory the worker reads, copied for the
// display when it is set up and at each flush that reaches it; the display draws the copy as it draws a resource.
@Suite struct VirglDeviceScanoutBlobTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let ram = TestRAM()
    let changes = VirglDeviceScanoutTests.Changes()

    func makeDevice() -> VirglDevice {
        let device = VirglDevice(
            renderer: renderer,
            displays: [
                GPUDisplay(width: 1920, height: 1080, edid: nil), GPUDisplay(width: 1280, height: 800, edid: nil),
            ])
        device.features = .offered
        let changes = changes
        device.displayChanged = { changes.take($0, $1) }
        return device
    }

    func type(_ device: VirglDevice, _ request: GPURequest) -> UInt32? {
        let reply = Mutex<Data?>(nil)
        device.execute(request, on: .control, backing: ram.regions(of: request)) { data in
            reply.withLock { $0 = data }
        }
        return reply.withLock { $0 }.map(R.type)
    }

    // virtio_gpu_set_scanout_blob: the rectangle, scanout, resource, framebuffer's size and format, strides, offsets.
    static func setScanoutBlob(
        _ scanout: UInt32, resource: UInt32, rectangle: [UInt32], width: UInt32 = 64, height: UInt32 = 64,
        format: UInt32 = 2, stride: UInt32 = 256, offset: UInt32 = 0
    ) -> GPURequest {
        R.request(
            R.header(0x010D) + rectangle.flatMap { R.bytes($0) } + R.words(scanout, resource, width, height, format, 0)
                + R.words(stride, 0, 0, 0) + R.words(offset, 0, 0, 0))
    }

    // Each byte names where it lies in the framebuffer: x, y, and the frame it came from.
    static func pixel(_ x: Int, _ y: Int, frame: UInt8) -> [UInt8] {
        [UInt8(x), UInt8(y), frame, 0xFF]
    }

    // A 64 by 64 framebuffer of guest memory in two pieces of RAM that do not touch, the second from row 32.
    func writeFramebuffer(frame: UInt8) {
        for y in 0..<64 {
            for x in 0..<64 {
                let offset = y < 32 ? y * 256 + x * 4 : 0x2_0000 + (y - 32) * 256 + x * 4
                for (index, byte) in Self.pixel(x, y, frame: frame).enumerated() {
                    ram.bytes.storeBytes(of: byte, toByteOffset: offset + index, as: UInt8.self)
                }
            }
        }
    }

    func guestBlob(_ device: VirglDevice, id: UInt32 = 1) {
        let entries: [(UInt64, UInt32)] = [(TestRAM.base, 8192), (TestRAM.base + 0x2_0000, 8192)]
        #expect(type(device, R.createBlob(id, memory: 1, flags: 0, blob: 0, size: 16384, entries: entries)) == 0x1100)
    }

    // The copy's pixels, rows of the rectangle from its top left corner.
    static func expected(x: Int, y: Int, width: Int, height: Int, frame: UInt8) -> [UInt8] {
        (y..<y + height).flatMap { row in (x..<x + width).flatMap { pixel($0, row, frame: frame) } }
    }

    @Test func copiesAGuestBlobsRectangleAcrossItsPieces() throws {
        let device = makeDevice()
        writeFramebuffer(frame: 1)
        guestBlob(device)
        #expect(type(device, Self.setScanoutBlob(1, resource: 1, rectangle: [8, 4, 16, 40])) == 0x1100)
        let copy = try #require(renderer.current.copies[1])
        #expect(copy.width == 16 && copy.height == 40 && copy.order == .bgra)
        #expect(copy.pixels == Self.expected(x: 8, y: 4, width: 16, height: 40, frame: 1), "rows past row 32 too")
        let shown = GPUScanout(
            resource: 1, rectangle: GPURectangle(x: 8, y: 4, width: 16, height: 40), isCopy: true)
        #expect(device.scanouts[1] == shown && device.frame(of: 1).copy == 1 && device.frame(of: 0).copy == nil)
        #expect(changes.taken().map(\.scanout) == [1])

        // A flush the rectangle meets copies again; one beside it does not.
        writeFramebuffer(frame: 2)
        #expect(type(device, VirglDeviceScanoutTests.flush(1, x: 40, width: 8, height: 8)) == 0x1100)
        #expect(renderer.current.copiesMade == 1)
        #expect(type(device, VirglDeviceScanoutTests.flush(1, x: 0, width: 64, height: 64)) == 0x1100)
        #expect(renderer.current.copies[1]?.pixels == Self.expected(x: 8, y: 4, width: 16, height: 40, frame: 2))
        let flushed = changes.taken()
        #expect(flushed.count == 1 && flushed[0].scanout == 1 && flushed[0].change == .flushed)
        #expect(renderer.current.violations.isEmpty)
    }

    // A Venus driver scans out host memory its context made, which the worker reads as the render server shares it.
    @Test func copiesAHostBlobTheWorkerReads() throws {
        let device = makeDevice()
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100)
        #expect(type(device, R.createBlob(2, flags: 0, blob: 9, size: 32768)) == 0x1100)
        let request = Self.setScanoutBlob(
            0, resource: 2, rectangle: [0, 0, 32, 16], width: 32, height: 16, format: 67, stride: 128, offset: 4096)
        #expect(type(device, request) == 0x1200, "host memory the display cannot read")
        #expect(device.scanouts[0] == nil && renderer.current.copies.isEmpty)

        renderer.update { $0.displayable.insert(2) }
        #expect(type(device, request) == 0x1100)
        renderer.fillDisplayBytes(ofBlob: 2, at: 4096, with: [1, 2, 3, 4])
        #expect(type(device, VirglDeviceScanoutTests.flush(2, x: 0, width: 32, height: 16)) == 0x1100)
        let copy = try #require(renderer.current.copies[0])
        #expect(copy.order == .rgba && copy.width == 32 && copy.height == 16)
        #expect(Array(copy.pixels.prefix(8)) == [1, 2, 3, 4, 0, 0, 0, 0])
    }

    // A Windows 3D driver flips among three host blobs and flushes the whole display at each present: shown in place,
    // nothing is copied at the flip or the flush, where a 5120 by 2724 copy held the renderer's thread for 5 to 11 ms,
    // twice a frame, and every request of the guest's waited behind it. Guest memory, and host memory the renderer
    // cannot read in place, are copied as before.
    @Test func showsAHostBlobInPlaceAndCopiesNothingAtItsFlips() throws {
        let device = makeDevice()
        renderer.update { $0.showsInPlace = true }
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100)
        for id: UInt32 in 2...4 {
            #expect(type(device, R.createBlob(id, flags: 0, blob: UInt64(id), size: 32768)) == 0x1100)
            renderer.update { $0.displayable.insert(id) }
        }
        func flip(to id: UInt32, rectangle: [UInt32] = [0, 0, 32, 16]) -> UInt32? {
            type(
                device,
                Self.setScanoutBlob(
                    0, resource: id, rectangle: rectangle, width: 32, height: 16, format: 1, stride: 128,
                    offset: 4096))
        }
        for id: UInt32 in [2, 3, 4, 2] {
            #expect(flip(to: id) == 0x1100)
            #expect(type(device, VirglDeviceScanoutTests.flush(id, x: 0, width: 32, height: 16)) == 0x1100)
        }
        #expect(renderer.current.copiesMade == 0, "nothing copied at a flip or a flush")
        #expect(renderer.current.showsMade == 4)
        let inPlace = FakeGPURenderer.Shown(blob: 2, offset: 4096, rowBytes: 128, width: 32, height: 16, order: .bgra)
        #expect(renderer.current.shown[0] == inPlace)
        #expect(device.scanouts[0]?.isCopy == true && device.frame(of: 0).copy == 0)
        #expect(changes.taken().filter { $0.change == .flushed }.count == 4, "each flush is a frame")

        #expect(flip(to: 3, rectangle: [4, 2, 8, 8]) == 0x1100)
        #expect(renderer.current.shown[0]?.offset == 4096 + 2 * 128 + 4 * 4, "from the rectangle's first pixel")

        renderer.update { $0.showsInPlace = false }
        #expect(flip(to: 4) == 0x1100)
        #expect(type(device, VirglDeviceScanoutTests.flush(4, x: 0, width: 32, height: 16)) == 0x1100)
        #expect(renderer.current.copiesMade == 2 && renderer.current.shown[0] == nil, "copied at the set and flush")

        renderer.update { $0.showsInPlace = true }
        writeFramebuffer(frame: 1)
        guestBlob(device, id: 5)
        #expect(type(device, Self.setScanoutBlob(1, resource: 5, rectangle: [0, 0, 64, 64])) == 0x1100)
        #expect(renderer.current.copiesMade == 3 && renderer.current.shown[1] == nil, "guest memory is copied")

        #expect(flip(to: 2) == 0x1100)
        #expect(renderer.current.shown[0]?.blob == 2)
        #expect(type(device, Self.setScanoutBlob(0, resource: 0, rectangle: [0, 0, 0, 0])) == 0x1100)
        #expect(renderer.current.shown[0] == nil && device.scanouts[0] == nil, "the scanout off")
        #expect(renderer.current.violations.isEmpty)
    }

    // Only what the display can read whole: a known format, the rectangle inside the framebuffer, rows of at least
    // its width, and the last shown byte inside the blob.
    @Test func refusesALayoutTheBlobDoesNotHold() {
        let device = makeDevice()
        guestBlob(device)
        let refusals: [GPURequest] = [
            Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 16, 16], format: 3),
            Self.setScanoutBlob(0, resource: 1, rectangle: [60, 0, 8, 8]),
            Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 0, 8]),
            Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 16, 16], stride: 252),
            Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64], offset: 4),
            Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64], stride: 260),
            Self.setScanoutBlob(
                0, resource: 1, rectangle: [0, 0, 4097, 1], width: 4097, height: 1, stride: 4097 * 4),
        ]
        for request in refusals {
            #expect(type(device, request) == 0x1205)
        }
        #expect(type(device, Self.setScanoutBlob(2, resource: 1, rectangle: [0, 0, 8, 8])) == 0x1202)
        #expect(type(device, Self.setScanoutBlob(0, resource: 9, rectangle: [0, 0, 8, 8])) == 0x1203)
        #expect(type(device, R.create2D(3)) == 0x1100)
        #expect(
            type(device, Self.setScanoutBlob(0, resource: 3, rectangle: [0, 0, 8, 8])) == 0x1205,
            "a resource that is not a blob")
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64])) == 0x1100, "the whole")
        #expect(device.scanouts.compactMap(\.self).count == 1)
    }

    // A copy holds a display of 64 MiB at 4 bytes a pixel, up to 8192 a side: a Windows 5K display's 5120 by 2880 and
    // 8192 by 2048, not 8192 by 2049, 8193 by 1 or 1 by 8193, though each blob holds its rectangle (ADR-0206).
    @Test func copiesA5KDisplayAndNoMore() throws {
        let device = makeDevice()
        #expect(type(device, R.contextCreate(1, contextInit: 2)) == 0x1100)
        func show(_ id: UInt32, width: UInt32, height: UInt32) -> UInt32? {
            let stride = width * 4
            let size = (UInt64(stride) * UInt64(height) + 16383) / 16384 * 16384
            #expect(type(device, R.createBlob(id, flags: 0, blob: UInt64(id), size: size)) == 0x1100)
            renderer.update { $0.displayable.insert(id) }
            return type(
                device,
                Self.setScanoutBlob(
                    0, resource: id, rectangle: [0, 0, width, height], width: width, height: height, stride: stride))
        }
        #expect(show(2, width: 5120, height: 2880) == 0x1100)
        let copy = try #require(renderer.current.copies[0])
        #expect(copy.width == 5120 && copy.height == 2880 && copy.pixels.count == 5120 * 2880 * 4)
        #expect(show(3, width: 8192, height: 2049) == 0x1205, "past 16777216 pixels")
        #expect(show(4, width: 8193, height: 1) == 0x1205, "past 8192 a side")
        #expect(show(5, width: 1, height: 8193) == 0x1205, "past 8192 a side")
        #expect(device.scanouts[0]?.resource == 2, "a refusal leaves the scanout")
        #expect(show(6, width: 8192, height: 2048) == 0x1100)
        #expect(renderer.current.copies[0]?.width == 8192 && renderer.current.violations.isEmpty)
    }

    // The copy goes with the scanout: turned off, set to a resource, its blob unreferenced, or a reset.
    @Test func dropsTheCopyWithTheScanout() throws {
        let device = makeDevice()
        writeFramebuffer(frame: 1)
        guestBlob(device)
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64])) == 0x1100)
        #expect(type(device, Self.setScanoutBlob(0, resource: 0, rectangle: [0, 0, 0, 0])) == 0x1100)
        #expect(renderer.current.copies[0] == nil && device.scanouts[0] == nil)

        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64])) == 0x1100)
        #expect(type(device, R.create2D(2, width: 64, height: 64)) == 0x1100)
        #expect(type(device, VirglDeviceScanoutTests.setScanout(0, resource: 2, width: 64, height: 64)) == 0x1100)
        #expect(renderer.current.copies[0] == nil && device.scanouts[0]?.isCopy == false)
        #expect(device.frame(of: 0).copy == nil)

        #expect(type(device, Self.setScanoutBlob(1, resource: 1, rectangle: [0, 0, 64, 64])) == 0x1100)
        #expect(type(device, R.unref(1)) == 0x1100)
        #expect(renderer.current.copies[1] == nil && device.scanouts[1] == nil)

        guestBlob(device, id: 4)
        #expect(type(device, Self.setScanoutBlob(1, resource: 4, rectangle: [0, 0, 64, 64])) == 0x1100)
        device.reset()
        #expect(renderer.current.copies.isEmpty && device.scanouts.allSatisfy { $0 == nil })
        #expect(renderer.current.violations.isEmpty)
    }

    // A Windows 3D driver scans out R10G10B10A2 for a 10-bit mode: the copy keeps its words, and the scanout tells the
    // format, which the window's layer follows; an 8-bit blob's copy is B8G8R8A8 again. B10G10R10A2 is not taken.
    @Test func copiesA10BitBlobAsItLies() throws {
        let device = makeDevice()
        writeFramebuffer(frame: 1)
        guestBlob(device)
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 16, 16], format: 131)) == 0x1205)
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 16, 16], format: 8)) == 0x1100)
        let copy = try #require(renderer.current.copies[0])
        #expect(copy.order == .rgb10a2 && copy.pixels == Self.expected(x: 0, y: 0, width: 16, height: 16, frame: 1))
        #expect(device.scanouts[0]?.format == 8 && device.scanouts[0]?.isCopy == true)
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 16, 16], format: 2)) == 0x1100)
        #expect(device.scanouts[0]?.format == 1 && renderer.current.copies[0]?.order == .bgra)
        #expect(renderer.current.violations.isEmpty)
    }

    // A copy the renderer refuses leaves the scanout as it was.
    @Test func aRefusedCopyLeavesTheScanout() {
        let device = makeDevice()
        writeFramebuffer(frame: 1)
        guestBlob(device)
        renderer.update { $0.failing.insert(.copy) }
        #expect(type(device, Self.setScanoutBlob(0, resource: 1, rectangle: [0, 0, 64, 64])) == 0x1200)
        #expect(device.scanouts[0] == nil && device.frame(of: 0).copy == nil)
    }
}

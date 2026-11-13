import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGPU

// A scanout carries its resource's virgl format, which the window's layer follows: a 16-bit floating-point resource
// is how a guest shows HDR (ADR-0206).
@Suite struct VirglDeviceScanoutFormatTests {
    typealias R = GPURequests

    let renderer = FakeGPURenderer()
    let ram = TestRAM()

    func send(_ device: VirglDevice, _ request: GPURequest) -> UInt32? {
        let reply = Mutex<Data?>(nil)
        device.execute(request, on: .control, backing: ram.regions(of: request)) { data in
            reply.withLock { $0 = data }
        }
        return reply.withLock { $0 }.map { R.type(of: $0) }
    }

    @Test func aScanoutCarriesItsResourcesFormat() {
        let device = VirglDevice(renderer: renderer, width: 2880, height: 1800, edid: nil)
        let rectangle = R.words(0, 0, 64, 32, 0)
        #expect(send(device, R.create3D(1, format: 94, bind: 1 << 1 | 1 << 18)) == 0x1100)
        #expect(send(device, R.request(R.header(0x0103) + rectangle + R.words(1))) == 0x1100)
        #expect(device.scanout?.format == 94 && device.scanout?.isCopy == false)
        #expect(send(device, R.create3D(2, format: 131)) == 0x1100)
        #expect(send(device, R.request(R.header(0x0103) + rectangle + R.words(2))) == 0x1100)
        #expect(device.scanout?.format == 131)
        #expect(send(device, R.create2D(3, format: 1)) == 0x1100)
        #expect(send(device, R.request(R.header(0x0103) + rectangle + R.words(3))) == 0x1100)
        #expect(device.scanout?.format == 1)
        #expect(send(device, R.request(R.header(0x0103) + R.words(0, 0, 0, 0, 0, 0))) == 0x1100)
        #expect(device.scanout == nil)
    }
}

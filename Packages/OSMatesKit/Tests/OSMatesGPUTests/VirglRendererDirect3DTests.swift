import Darwin
import Foundation
import OSMatesTesting
import OSMatesVirgl
import Testing

@testable import OSMatesGPU

// Direct3D contexts through the real render server, with no guest and no DXMT: a context, its capability set and its
// fences need DXMT only once the guest makes a device.
extension VirglRendererTests {
    // TBDR, MSAA_RTV_FORCED_SC1, MAP_DEFAULT_BUFFERS, SHADER_CACHE and D3D11_EXTERNAL_BUFFERS: what DXMT answers, with
    // no D3D12 and no DXIL.
    static let dxmtCapabilities: UInt32 = 0xB6

    @Test(.enabled(if: VenusBundle.server != nil)) func runsDirect3DContextsInTheRenderServer() throws {
        let folder = try #require(ANGLELibraries.folder)
        let venus = try #require(VenusBundle.server)
        let server = RenderServer(
            executable: venus.executable, driverManifest: venus.driverManifest,
            direct3D: venus.executable.deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Frameworks/\(RenderServer.direct3DLibrary)"))
        let made = Made()
        let gpu = VirglGPU(
            width: 1280, height: 800, edid: nil, limits: .windows, hostVisible: true, direct3D: true)
        try gpu.start {
            let renderer = try VirglRenderer(libraries: folder, renderServer: server)
            made.pid = renderer.renderServerProcess?.pid
            return renderer
        }
        gpu.driverReady(features: [.virgl, .edid, .resourceBlob, .contextInit])
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20, page: 4096))
        let ram = TestRAM()
        #expect(gpu.capsets == [1, 2, 4, 7])

        let info = try send(gpu, R.request(R.header(0x0108) + R.words(3, 0)), ram: ram)
        let words = (0..<3).map { offset in
            info.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24 + offset * 4, as: UInt32.self))
            }
        }
        #expect(words == [7, 0, 60], "60 bytes: the wire format, the capabilities and 13 reserved words")
        let capset = try send(gpu, R.request(R.header(0x0109) + R.words(7, 0)), ram: ram)
        #expect(R.type(of: capset) == 0x1103 && capset.count == 24 + 60)
        let (wire, capabilities) = capset.withUnsafeBytes {
            (
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self)),
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            )
        }
        #expect(wire == 2, "the wire format the signed package's user-mode driver takes")
        #expect(capabilities == Self.dxmtCapabilities)

        #expect(R.type(of: try send(gpu, R.contextCreate(1, name: "dwm.exe", contextInit: 7), ram: ram)) == 0x1100)
        #expect(R.type(of: try send(gpu, R.contextCreate(2, contextInit: 2), ram: ram)) == 0x1100)
        for (fence, ring): (UInt64, UInt8) in [(1 << 41, 0), ((1 << 41) + 1, 5)] {
            let fenced = try send(gpu, R.submit(1, [], fence: fence, ring: ring), ram: ram)
            #expect(R.type(of: fenced) == 0x1100 && R.fence(of: fenced) == fence, "ring \(ring)")
        }

        // An event ring's fence waits for the guest's arm of its event, and goes on its own socket to the context's
        // process; until the context goes, its reply waits, and the context's other rings still answer.
        let parked = Replies()
        gpu.execute(R.submit(1, [], fence: 9, ring: 40), on: .control, backing: nil, reply: parked.take)
        #expect(parked.arrived.wait(timeout: .now() + 0.5) == .timedOut)
        let after = try send(gpu, R.submit(1, [], fence: 10, ring: 6), ram: ram)
        #expect(R.type(of: after) == 0x1100 && R.fence(of: after) == 10)
        #expect(R.type(of: try send(gpu, R.request(R.header(0x0201, context: 1)), ram: ram)) == 0x1100)
        #expect(parked.arrived.wait(timeout: .now() + 10) == .success, "the context's end answers its fence")

        let counters = gpu.counters
        #expect(counters.rendererErrors == 0 && counters.serverContexts == 0 && counters.peakServerContexts == 1)
        let pid = try #require(made.pid)
        gpu.stop()
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the server is gone")
    }

    // The capability word of the Direct3D set a Windows guest's device reads, from a renderer on `server`.
    func direct3DCapabilities(_ server: RenderServer, direct3D12: Bool) throws -> UInt32 {
        let folder = try #require(ANGLELibraries.folder)
        let gpu = VirglGPU(width: 1280, height: 800, edid: nil, limits: .windows, hostVisible: true, direct3D: true)
        try gpu.start { try VirglRenderer(libraries: folder, renderServer: server, direct3D12: direct3D12) }
        defer { gpu.stop() }
        gpu.driverReady(features: [.virgl, .edid, .resourceBlob, .contextInit])
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20, page: 4096))
        let capset = try send(gpu, R.request(R.header(0x0109) + R.words(7, 0)), ram: TestRAM())
        try #require(R.type(of: capset) == 0x1103 && capset.count == 24 + 60)
        return capset.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self)) }
    }

    // Direct3D 12 and DXIL only with the worker's switch and a backend that exports D3D12CreateDevice, which the
    // renderer reads from the library's exports without loading it.
    @Test(.enabled(if: VenusBundle.server != nil)) func offersDirect3D12WhereTheSwitchAndTheBackendHaveIt() throws {
        let venus = try #require(VenusBundle.server)
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-d3d12-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func backend(exporting symbol: String) throws -> RenderServer {
            let library = folder.appending(path: "\(symbol).dylib")
            try ExportingLibrary.write(exporting: symbol, to: library)
            return RenderServer(executable: venus.executable, driverManifest: venus.driverManifest, direct3D: library)
        }
        let direct3D12 = try backend(exporting: "_D3D12CreateDevice")
        let direct3D11 = try backend(exporting: "_D3D11CreateDevice")
        let both = Self.dxmtCapabilities | GPUProtocol.Capset.direct3D12 | GPUProtocol.Capset.dxil

        #expect(try direct3DCapabilities(direct3D12, direct3D12: true) == both)
        #expect(try direct3DCapabilities(direct3D12, direct3D12: false) == Self.dxmtCapabilities, "the switch off")
        #expect(try direct3DCapabilities(direct3D11, direct3D12: true) == Self.dxmtCapabilities, "no Direct3D 12")
    }

    // `make dxmt`'s library has Direct3D 12, which the set offers only with the switch.
    @Test(.enabled(if: VenusBundle.server != nil && DXMTLibrary.path != nil))
    func offersDXMTsDirect3D12OnlyWithTheSwitch() throws {
        let venus = try #require(VenusBundle.server)
        let server = RenderServer(
            executable: venus.executable, driverManifest: venus.driverManifest,
            direct3D: URL(filePath: try #require(DXMTLibrary.path)))
        #expect(try direct3DCapabilities(server, direct3D12: true) == 0xF7)
        #expect(try direct3DCapabilities(server, direct3D12: false) == Self.dxmtCapabilities)
    }

    // A bundle without DXMT offers no Direct3D, and a Windows guest's driver gets Venus alone.
    @Test(.enabled(if: VenusBundle.server != nil)) func offersNoDirect3DWithoutDXMT() throws {
        let folder = try #require(ANGLELibraries.folder)
        let server = try #require(VenusBundle.server)
        #expect(server.direct3D == nil)
        let gpu = VirglGPU(
            width: 1280, height: 800, edid: nil, limits: .windows, hostVisible: true, direct3D: true)
        try gpu.start { try VirglRenderer(libraries: folder, renderServer: server) }
        defer { gpu.stop() }
        gpu.driverReady(features: [.virgl, .edid, .resourceBlob, .contextInit])
        gpu.attach(sharedMemory: FakeGPUSharedMemory(size: 1 << 20, page: 4096))
        #expect(gpu.capsets == [1, 2, 4])
        #expect(R.type(of: try send(gpu, R.contextCreate(1, contextInit: 7), ram: TestRAM())) == 0x1205)
    }
}

// A dylib of an arm64 Mach-O header and an export trie with one name, at address 0: all the renderer reads of a
// backend library to tell whether it has Direct3D 12.
enum ExportingLibrary {
    static func write(exporting symbol: String, to url: URL) throws {
        // The root exports nothing and has one edge, the whole name, to a leaf that exports it with flags 0 at 0.
        var trie: [UInt8] = [0, 1] + Array(symbol.utf8) + [0]
        let leaf = trie.count + 1
        try #require(leaf < 0x80, "the leaf's offset is one byte of ULEB128")
        trie += [UInt8(leaf), 2, 0, 0, 0]
        var file = Data()
        func append(_ words: [UInt32]) {
            for word in words {
                withUnsafeBytes(of: word.littleEndian) { file.append(contentsOf: $0) }
            }
        }
        // mach_header_64: MH_MAGIC_64, CPU_TYPE_ARM64, any subtype, MH_DYLIB, one command of 16 bytes.
        append([0xFEED_FACF, 0x0100_000C, 0, 6, 1, 16, 0, 0])
        // LC_DYLD_EXPORTS_TRIE, with the trie right after it.
        append([0x8000_0033, 16, 48, UInt32(trie.count)])
        file.append(contentsOf: trie)
        try file.write(to: url)
    }
}

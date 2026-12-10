import Darwin
import Foundation
import Metal
import OSMatesVirgl
import Testing

// The render server's process: what crosses into it, its process group and its end.
@Suite(.timeLimit(.minutes(1)))
struct RenderServerTests {
    static func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(10_000)
        }
        return true
    }

    static func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    static func read(_ file: URL) -> String? {
        try? String(contentsOf: file, encoding: .utf8)
    }

    @Test func liesInTheBundle() {
        let server = RenderServer.inBundle(
            URL(filePath: "/Applications/OSMates.app/Contents/Helpers/OSMatesWorker.app"))
        #expect(server.executable.path.hasSuffix("OSMatesWorker.app/Contents/Helpers/virgl_render_server"))
        #expect(server.driverManifest.path.hasSuffix("Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json"))
    }

    // DXMT sits beside the Vulkan loader in the bundle's Frameworks, where the server's rpath finds it by name.
    @Test func runsDirect3DOnlyWhereTheBundleHasDXMT() throws {
        let bundle = FileManager.default.temporaryDirectory.appending(path: "osmates-dxmt-\(UUID().uuidString)")
        #expect(RenderServer.inBundle(bundle).direct3D == nil)
        let library = bundle.appending(path: "Contents/Frameworks/libdxmt-native.dylib")
        try FileManager.default.createDirectory(
            at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: library)
        #expect(RenderServer.inBundle(bundle).direct3D == library)
        #expect(library.lastPathComponent == RenderServer.direct3DLibrary)
    }

    // What a Direct3D context's process gets from `make dxmt`'s DXMT, with no guest: directx-native's DXN_ABI_VERSION,
    // which virglrenderer's Direct3D renderer checks, and a Direct3D 11 device on this Mac's GPU.
    @Test(.enabled(if: DXMTLibrary.path != nil)) func dxmtMakesADeviceForTheRenderer() throws {
        // DXMT otherwise writes a log file into the working directory.
        setenv("DXMT_LOG_PATH", "none", 1)
        let handle = try #require(
            dlopen(try #require(DXMTLibrary.path), RTLD_NOW | RTLD_LOCAL),
            "\(dlerror().map { String(cString: $0) } ?? "")")
        typealias Version = @convention(c) () -> UInt32
        let version = unsafeBitCast(try #require(dlsym(handle, "dxmt_native_abi_version")), to: Version.self)
        #expect(version() == 1)

        typealias CreateDevice =
            @convention(c) (
                OpaquePointer?, Int32, OpaquePointer?, UInt32, UnsafePointer<UInt32>?, UInt32, UInt32,
                UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<UInt32>?,
                UnsafeMutablePointer<UnsafeMutableRawPointer?>?
            ) -> Int32
        let create = unsafeBitCast(try #require(dlsym(handle, "D3D11CreateDevice")), to: CreateDevice.self)
        var device: UnsafeMutableRawPointer?
        var context: UnsafeMutableRawPointer?
        var level: UInt32 = 0
        // D3D_DRIVER_TYPE_HARDWARE, every feature level it has, D3D11_SDK_VERSION.
        let result = create(nil, 1, nil, 0, nil, 0, 7, &device, &level, &context)

        #expect(result == 0)
        #expect(level >= 0xB000, "D3D_FEATURE_LEVEL_11_0 or above")
        for object in [context, device].compactMap(\.self) {
            DXMTLibrary.release(object)
        }
    }

    // DXMT's Direct3D 12 as a Direct3D context's process binds it behind the Debug switch: a device, the root
    // signature serializer's own ABI, and the heap import, whose placed buffer maps the pages it was given.
    @Test(.enabled(if: DXMTLibrary.direct3D12Path != nil)) func dxmtMakesADirect3D12DeviceForTheRenderer() throws {
        setenv("DXMT_LOG_PATH", "none", 1)
        let handle = try #require(
            dlopen(try #require(DXMTLibrary.direct3D12Path), RTLD_NOW | RTLD_LOCAL),
            "\(dlerror().map { String(cString: $0) } ?? "")")
        typealias Object = UnsafeMutableRawPointer
        typealias Out = UnsafeMutablePointer<Object?>
        func function<T>(_ name: String, as type: T.Type) throws -> T {
            unsafeBitCast(try #require(dlsym(handle, name), "\(name)"), to: type)
        }
        func method<T>(_ object: Object, _ slot: Int, as type: T.Type) -> T {
            unsafeBitCast(object.load(as: UnsafePointer<UnsafeRawPointer>.self)[slot], to: type)
        }
        let device = DXMTLibrary.iid(0x1898_19F1, 0x1DB6, 0x4B57, [0xBE, 0x54, 0x18, 0x21, 0x33, 0x9B, 0x85, 0xF7])
        let heap = DXMTLibrary.iid(0x6B3B_2502, 0x6E51, 0x45B3, [0x90, 0xEE, 0x98, 0x84, 0x26, 0x5E, 0x8D, 0xF3])
        let resource = DXMTLibrary.iid(0x6964_42BE, 0xA72E, 0x4059, [0xBC, 0x79, 0x5B, 0x5C, 0x98, 0x04, 0x0F, 0xAD])

        let create = try function(
            "D3D12CreateDevice", as: (@convention(c) (Object?, UInt32, UnsafeRawPointer, Out) -> Int32).self)
        var d3d12: Object?
        #expect(create(nil, 0xB000, device, &d3d12) == 0, "D3D_FEATURE_LEVEL_11_0")
        let made = try #require(d3d12)
        defer { DXMTLibrary.release(made) }

        // D3D12_ROOT_SIGNATURE_DESC with no parameters and ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT, at offset 32.
        let serialize = try function(
            "D3D12SerializeRootSignature", as: (@convention(c) (UnsafeRawPointer, UInt32, Out, Out) -> Int32).self)
        let rootSignature: [UInt64] = [0, 0, 0, 0, 1]
        var blob: Object?
        var error: Object?
        #expect(rootSignature.withUnsafeBytes { serialize($0.baseAddress!, 1, &blob, &error) } == 0)
        let serialized = try #require(blob)
        #expect(method(serialized, 4, as: (@convention(c) (Object) -> Int).self)(serialized) > 0, "GetBufferSize")
        DXMTLibrary.release(serialized)

        let page = Int(getpagesize())
        var template = Array(
            FileManager.default.temporaryDirectory.appending(path: "osmates-d3d12-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        try #require(fd >= 0)
        unlink(template)
        defer { close(fd) }
        try #require(ftruncate(fd, off_t(16 * page)) == 0)
        let mine: UnsafeMutableRawPointer = mmap(nil, 16 * page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        try #require(mine != UnsafeMutableRawPointer(bitPattern: -1))
        defer { munmap(mine, 16 * page) }

        let open = try function(
            "dxmt_open_existing_heap_from_fd",
            as: (@convention(c) (Object, Int32, UInt64, UInt64, UInt32, UInt32, UnsafeRawPointer, Out) -> Int32).self)
        var imported: Object?
        // A window of 8 pages from page 4, D3D12_HEAP_TYPE_UPLOAD, D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS.
        #expect(open(made, fd, UInt64(4 * page), UInt64(8 * page), 2, 0xC0, heap, &imported) == 0)
        let window = try #require(imported)
        var refused: Object?
        #expect(open(made, fd, UInt64(4 * page), UInt64(8 * page), 1, 0, heap, &refused) != 0, "DEFAULT")

        // D3D12_RESOURCE_DESC of a 4 KiB row-major buffer: dimension, alignment, width, height, depth and mips,
        // format and sample count, quality and layout, flags.
        let buffer: [UInt64] = [1, 0, 4096, 1 | 1 << 32 | 1 << 48, 1 << 32, 1 << 32, 0]
        typealias Place =
            @convention(c) (Object, Object, UInt64, UnsafeRawPointer, UInt32, UnsafeRawPointer?, UnsafeRawPointer, Out)
            -> Int32
        let place = method(made, 29, as: Place.self)
        var placed: Object?
        // 64 KiB into the heap, GENERIC_READ.
        let placing = buffer.withUnsafeBytes {
            place(made, window, 65536, $0.baseAddress!, 0xAC3, nil, resource, &placed)
        }
        #expect(placing == 0)
        DXMTLibrary.release(window)
        let mapped = try #require(placed)
        defer { DXMTLibrary.release(mapped) }
        var pointer: Object?
        let map = method(mapped, 8, as: (@convention(c) (Object, UInt32, UnsafeRawPointer?, Out) -> Int32).self)
        #expect(map(mapped, 0, nil, &pointer) == 0)
        let contents = try #require(pointer)
        let alias = mine + 4 * page + 65536
        memset(alias, 0x5A, 4096)
        #expect(contents.load(fromByteOffset: 4095, as: UInt8.self) == 0x5A, "a write to the memory, seen through Map")
        memset(contents, 0xA5, 4096)
        #expect(alias.load(as: UInt8.self) == 0xA5, "a write through Map, seen in the memory")
    }

    @Test func namesWhatKeepsVenusOff() throws {
        let server = try StandIn.server(script: "exit 0")
        let missing = RenderServer(executable: server.executable, driverManifest: server.driverManifest)
        try FileManager.default.removeItem(at: missing.driverManifest)
        #expect(missing.unavailability() == "the Vulkan driver is missing")
        let noServer = RenderServer(
            executable: server.executable.appending(path: "nothing"), driverManifest: server.driverManifest)
        #expect(noServer.unavailability() == "the render server is missing")
        let ready = try StandIn.server(script: "exit 0")
        #expect(ready.unavailability(device: nil) == "the Mac's GPU has no Metal 4")
        if let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) {
            #expect(ready.unavailability(device: device) == nil)
        }
    }

    // Only the socket and three variables cross, none of the worker's descriptors or environment.
    @Test func startsWithNothingOfTheWorkers() throws {
        let out = FileManager.default.temporaryDirectory.appending(path: "osmates-render-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let server = try StandIn.server(
            script: """
                /usr/bin/env > '\(out.path)/environment'
                /bin/pwd > '\(out.path)/folder'
                /bin/ls /dev/fd > '\(out.path)/descriptors.part'
                /bin/mv '\(out.path)/descriptors.part' '\(out.path)/descriptors'
                """)
        let null = open("/dev/null", O_RDONLY)
        let leaked = dup2(null, 200)
        close(null)
        defer { close(leaked) }
        setenv("OSMATES_RENDER_SERVER_CANARY", "1", 1)
        defer { unsetenv("OSMATES_RENDER_SERVER_CANARY") }
        let (process, socket) = try RenderServerProcess.launch(server)
        defer {
            process.stop()
            close(socket)
        }
        let descriptors = out.appending(path: "descriptors")
        #expect(Self.waitUntil { FileManager.default.fileExists(atPath: descriptors.path) })
        let listed = Set((Self.read(descriptors) ?? "").split(separator: "\n").compactMap { Int($0) })
        #expect(!listed.contains(200), "a descriptor the worker left open")
        #expect(listed.isSuperset(of: [0, 1, 2]))
        let environment = Dictionary(
            (Self.read(out.appending(path: "environment")) ?? "").split(separator: "\n").map { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                return (parts[0], parts.count > 1 ? parts[1] : "")
            }, uniquingKeysWith: { first, _ in first })
        #expect(environment["VK_DRIVER_FILES"] == server.driverManifest.path)
        #expect(environment["VK_LOADER_LAYERS_DISABLE"] == "~all~")
        #expect(environment["RENDER_SERVER_EXEC_PATH"] == server.executable.path)
        for name in ["OSMATES_RENDER_SERVER_CANARY", "HOME", "TMPDIR", "USER"] {
            #expect(environment[name] == nil, "\(name)")
        }
        #expect(Self.read(out.appending(path: "folder")) == "/\n")
    }

    // The server and every process it starts share a group, which `stop` ends.
    @Test func endsTheServerAndItsProcesses() throws {
        let out = FileManager.default.temporaryDirectory.appending(path: "osmates-render-group-\(UUID().uuidString)")
        let server = try StandIn.server(script: "/bin/sleep 600 & echo $! > '\(out.path)'; wait")
        let (process, socket) = try RenderServerProcess.launch(server)
        defer { close(socket) }
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(socket, SOL_SOCKET, SO_TYPE, &type, &length) == 0 && type == SOCK_STREAM)
        #expect(getpgid(process.pid) == process.pid)
        #expect(Self.waitUntil { Self.read(out).flatMap { Int32($0.trimmingCharacters(in: .newlines)) } != nil })
        let child = try #require(Self.read(out).flatMap { pid_t($0.trimmingCharacters(in: .newlines)) })
        #expect(getpgid(child) == process.pid, "its child is in its group")
        #expect(!process.hasEnded)
        process.stop()
        #expect(process.hasEnded && Self.isGone(process.pid))
        #expect(Self.waitUntil { Self.isGone(child) }, "the child went with it")
        var byte: UInt8 = 0
        #expect(recv(socket, &byte, 1, 0) == 0, "the server's end closed")
        process.stop()
    }

    @Test func noticesAServerThatEnds() throws {
        let (process, socket) = try RenderServerProcess.launch(try StandIn.server(script: "exit 3"))
        defer { close(socket) }
        #expect(Self.waitUntil { process.hasEnded })
        #expect(Self.isGone(process.pid), "reaped")
        #expect(process.endedByItself == 3 << 8, "waitpid's status of exit 3")
        process.stop()
    }

    // The renderer closes its sockets before it stops the server, which then exits as at any stop: no end of its own.
    @Test func aServerThatExitsAsItIsStoppedDidNotEndByItself() throws {
        let (process, socket) = try RenderServerProcess.launch(
            try StandIn.server(script: #"/bin/cat <&"$2" > /dev/null; exit 255"#))
        process.willStop()
        close(socket)
        #expect(Self.waitUntil { Self.hasExited(process.pid) }, "the server exits once its socket closes")
        usleep(200_000)
        #expect(process.endedByItself == nil)
        #expect(!Self.isGone(process.pid), "left for stop to reap")
        process.stop()
        #expect(Self.isGone(process.pid))
    }

    // Exited and not reaped yet.
    static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
    }

    @Test func refusesAMissingServer() throws {
        let server = try StandIn.server(script: "exit 0")
        try FileManager.default.removeItem(at: server.executable)
        #expect(throws: RenderServerError.self) { _ = try RenderServerProcess.launch(server) }
    }
}

// `make dxmt`'s library, on a GPU DXMT takes: Apple7 and later, or Mac2.
enum DXMTLibrary {
    static let path: String? = {
        let library = ANGLELibraries.frameworks.appending(
            path: "libdxmt-native.xcframework/macos-arm64/\(RenderServer.direct3DLibrary)")
        guard FileManager.default.fileExists(atPath: library.path), let device = MTLCreateSystemDefaultDevice(),
            device.supportsFamily(.apple7) || device.supportsFamily(.mac2)
        else { return nil }
        return library.path
    }()

    // DXMT's Direct3D 12 device keeps its resources in a residency set, which a paravirtual GPU, as on CI's runners,
    // can't make.
    static let direct3D12Path: String? = {
        guard let path, let device = MTLCreateSystemDefaultDevice(),
            (try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor())) != nil
        else { return nil }
        return path
    }()

    // A GUID's 16 bytes as the API takes them.
    static func iid(_ data1: UInt32, _ data2: UInt16, _ data3: UInt16, _ data4: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: data1.littleEndian, Array.init) + withUnsafeBytes(of: data2.littleEndian, Array.init)
            + withUnsafeBytes(of: data3.littleEndian, Array.init) + data4
    }

    // IUnknown::Release, the third entry of a COM object's table.
    static func release(_ object: UnsafeMutableRawPointer) {
        typealias Release = @convention(c) (UnsafeMutableRawPointer) -> UInt32
        let table = object.load(as: UnsafePointer<UnsafeRawPointer>.self)
        _ = unsafeBitCast(table[2], to: Release.self)(object)
    }
}

// Scripts in the render server's place, which take its arguments and environment and do what a test says.
enum StandIn {
    static func server(script: String) throws -> RenderServer {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-stand-in-\(UUID().uuidString)")
        let server = RenderServer.inBundle(folder)
        for file in [server.executable, server.driverManifest] {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: server.executable)
        chmod(server.executable.path, 0o755)
        try Data("{}".utf8).write(to: server.driverManifest)
        return server
    }
}

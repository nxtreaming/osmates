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

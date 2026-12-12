import Darwin
import Foundation
import Metal
import os

// virglrenderer's render server, which runs each Venus context's Vulkan driver, and each Direct3D context's, in a
// process outside the worker.
public struct RenderServer: Equatable, Sendable {
    public var executable: URL
    // The Khronos loader's manifest of the one driver it may load.
    public var driverManifest: URL
    // DXMT, which a Direct3D context's process loads by its name from the server's rpath; nil runs no Direct3D.
    public var direct3D: URL?

    public init(executable: URL, driverManifest: URL, direct3D: URL? = nil) {
        self.executable = executable
        self.driverManifest = driverManifest
        self.direct3D = direct3D
    }

    // The name a Direct3D context's process opens DXMT by.
    public static let direct3DLibrary = "libdxmt-native.dylib"

    // The loader, the driver and DXMT are in the bundle's Frameworks, which the server's rpath names; a bundle without
    // DXMT runs no Direct3D.
    public static func inBundle(_ bundle: URL) -> RenderServer {
        let direct3D = bundle.appending(path: "Contents/Frameworks/\(direct3DLibrary)")
        return RenderServer(
            executable: bundle.appending(path: "Contents/Helpers/virgl_render_server"),
            driverManifest: bundle.appending(path: "Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json"),
            direct3D: FileManager.default.fileExists(atPath: direct3D.path) ? direct3D : nil)
    }

    // Nothing of the worker's: the one driver, no layers, and the server's own path for its contexts' processes.
    var environment: [String: String] {
        [
            "VK_DRIVER_FILES": driverManifest.path, "VK_LOADER_LAYERS_DISABLE": "~all~",
            "RENDER_SERVER_EXEC_PATH": executable.path,
        ]
    }

    // Why Venus cannot run on this Mac from these files, or nil when it can.
    public func unavailability(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return "the render server is missing"
        }
        guard FileManager.default.fileExists(atPath: driverManifest.path) else { return "the Vulkan driver is missing" }
        // KosmicKrisp draws with Metal 4.
        guard let device, device.supportsFamily(.metal4) else { return "the Mac's GPU has no Metal 4" }
        return nil
    }
}

public enum RenderServerError: Error, CustomStringConvertible {
    case socket(Int32)
    case spawn(Int32)

    public var description: String {
        switch self {
        case .socket(let code): "no socket for the render server: \(String(cString: strerror(code)))"
        case .spawn(let code): "the render server did not start: \(String(cString: strerror(code)))"
        }
    }
}

// The render server and its contexts' processes in a process group of their own, which `stop` ends.
public final class RenderServerProcess: @unchecked Sendable {
    private enum Phase {
        case running
        case ended(Int32)
        // The worker ends it: the end of its sockets or `stop` is no end of its own.
        case stopping
        case stopped
    }

    public let pid: pid_t
    // `phase` guards itself; the exit source, or a reader that looks first, reaps the server when it ends on its own.
    private let phase = OSAllocatedUnfairLock(initialState: Phase.running)
    private let exits: any DispatchSourceProcess
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")

    private init(pid: pid_t) {
        self.pid = pid
        exits = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
    }

    deinit {
        stop()
    }

    // The worker's end of an AF_UNIX stream socket to the server, which virglrenderer's proxy takes.
    public static func launch(_ server: RenderServer) throws -> (process: RenderServerProcess, socket: Int32) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw RenderServerError.socket(errno) }
        for end in pair {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The server logs to the system log; only its socket goes across.
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addinherit_np(&actions, pair[1])
        posix_spawn_file_actions_addchdir(&actions, "/")
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        var noSignal = sigset_t()
        sigemptyset(&noSignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)
        let arguments = [server.executable.path, "--socket-fd", String(pair[1])]
        let environment = server.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let result = withCStrings(arguments) { argv in
            withCStrings(environment) { envp in
                posix_spawn(&pid, server.executable.path, &actions, &attributes, argv, envp)
            }
        }
        close(pair[1])
        guard result == 0 else {
            close(pair[0])
            throw RenderServerError.spawn(result)
        }
        let process = RenderServerProcess(pid: pid)
        process.watch()
        logger.notice("The render server runs as process \(pid, privacy: .public)")
        return (process, pair[0])
    }

    // A server that ended before the source was there is seen at once.
    private func watch() {
        exits.setEventHandler { [weak self] in self?.reapIfEnded() }
        exits.activate()
        reapIfEnded()
    }

    private func reapIfEnded() {
        let status: Int32? = phase.withLock { phase in
            guard case .running = phase else { return nil }
            var status: Int32 = 0
            guard waitpid(pid, &status, WNOHANG) == pid else { return nil }
            phase = .ended(status)
            return status
        }
        guard let status else { return }
        exits.cancel()
        Self.logger.error(
            "The render server ended by itself, \(Self.describe(status), privacy: .public); Venus stops until a restart"
        )
    }

    // Readers look at the process themselves: the exit source's utility queue may not have run yet on a busy Mac.
    public var hasEnded: Bool {
        reapIfEnded()
        return phase.withLock { phase in
            if case .running = phase { return false }
            return true
        }
    }

    // Its status when it ended before anyone stopped it, which the log names.
    public var endedByItself: Int32? {
        reapIfEnded()
        return phase.withLock { phase in
            if case .ended(let status) = phase { return status }
            return nil
        }
    }

    // Before the renderer closes its sockets: the server's exit after that is the stop's, and `stop` reaps it.
    public func willStop() {
        reapIfEnded()
        phase.withLock { phase in
            if case .running = phase { phase = .stopping }
        }
        exits.cancel()
    }

    // One that ended by itself was reaped: its group's number may be another's, and its contexts end with sockets.
    public func stop() {
        let wasLive = phase.withLock { phase in
            let live =
                switch phase {
                case .running, .stopping: true
                case .ended, .stopped: false
                }
            phase = .stopped
            return live
        }
        exits.cancel()
        guard wasLive else { return }
        killpg(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
    }

    static func describe(_ status: Int32) -> String {
        let signal = status & 0x7F
        return signal == 0 ? "status \((status >> 8) & 0xFF)" : "signal \(signal)"
    }
}

// The strings as a NULL-terminated array of C strings for the length of `body`.
private func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
    let pointers = strings.map { strdup($0) } + [nil]
    defer {
        for pointer in pointers {
            free(pointer)
        }
    }
    return body(pointers)
}

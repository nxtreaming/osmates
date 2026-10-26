import Darwin
import Foundation

func bindLoopback(_ fd: Int32, _ port: UInt16) -> Int32 {
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian; a.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
}
let spawning = CommandLine.arguments.contains("spawn")
let useProcess = CommandLine.arguments.contains("process")
let stop = UnsafeMutablePointer<Int32>.allocate(capacity: 1); stop.pointee = 0
var spawns = 0
let spawner = Thread {
    while stop.pointee == 0 && spawning {
        if useProcess {
            let p = Process(); p.executableURL = URL(filePath: "/usr/bin/true"); try? p.run(); p.waitUntilExit()
        } else {
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
            posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, nil)
            var status: Int32 = 0; waitpid(pid, &status, 0)
        }
        spawns += 1
    }
}
spawner.start()
var failures = 0
let iterations = 20000
for i in 0..<iterations {
    let port = UInt16(30_000 + (i % 3000))
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    guard bindLoopback(fd, port) == 0 else { close(fd); continue }
    listen(fd, 16)
    close(fd)
    let again = socket(AF_INET, SOCK_STREAM, 0)
    if bindLoopback(again, port) != 0 { failures += 1 }
    close(again)
}
stop.pointee = 1
print("spawning=\(spawning) process=\(useProcess) iterations=\(iterations) spawns=\(spawns) bind-after-close failures=\(failures)")

// Probe of osmates-remoted's sandbox without launchd; README.md has its checks and results (ADR-0150 point 2).
// Usage: helper-probe listen <port> | lookup <name>... | signature <app>

import Foundation
import Network
import Security
import Darwin

setvbuf(stdout, nil, _IOLBF, 0)
let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
print("sandboxed: \(sandboxed)")

@_silgen_name("bootstrap_look_up")
func bootstrap_look_up(_ bp: mach_port_t, _ name: UnsafePointer<CChar>, _ sp: UnsafeMutablePointer<mach_port_t>)
    -> kern_return_t

var bootstrapPort: mach_port_t = 0
task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrapPort)

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "listen":
    let port = NWEndpoint.Port(rawValue: UInt16(arguments.dropFirst().first ?? "0") ?? 0) ?? .any
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
    parameters.allowLocalEndpointReuse = true
    let listener: NWListener
    do {
        listener = try NWListener(using: parameters)
    } catch {
        print("listen: \(error)")
        exit(1)
    }
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready: print("listening: 127.0.0.1:\(listener.port?.rawValue ?? 0)")
        case .failed(let error):
            print("listen failed: \(error)")
            exit(1)
        default: break
        }
    }
    listener.newConnectionHandler = { connection in
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            print("request: \(request.split(separator: "\r\n").first ?? "")")
            let body = "sandboxed=\(sandboxed)\n"
            let answer = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in
                connection.cancel()
                exit(0)
            })
        }
    }
    listener.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
        print("no request in 30 s")
        exit(2)
    }
    dispatchMain()
case "lookup":
    for name in arguments.dropFirst() {
        var port: mach_port_t = 0
        let result = bootstrap_look_up(bootstrapPort, name, &port)
        print("lookup \(name): \(result == KERN_SUCCESS ? "found" : "kern_return \(result)")")
        if port != 0 {
            mach_port_deallocate(mach_task_self_, port)
        }
    }
case "signature":
    guard let path = arguments.dropFirst().first else { exit(64) }
    var code: SecStaticCode?
    var status = SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &code)
    guard status == errSecSuccess, let code else {
        print("signature: OSStatus \(status)")
        exit(1)
    }
    var information: CFDictionary?
    status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
    let values = information as? [String: Any] ?? [:]
    let identifier = values[kSecCodeInfoIdentifier as String] as? String ?? "none"
    let digest = (values[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined() ?? "none"
    print("signature: OSStatus \(status), identifier \(identifier), cdhash \(digest)")
default:
    print("usage: helper-probe listen <port> | lookup <name>... | signature <app>")
    exit(64)
}

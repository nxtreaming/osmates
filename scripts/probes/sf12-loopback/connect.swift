// Loopback connection probe: what a Network.framework connection the worker's relay could open reaches on the Mac.
import Foundation
import Network

let arguments = Array(CommandLine.arguments.dropFirst())
let listener = try NWListener(using: .tcp)
let ready = DispatchSemaphore(value: 0)
listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
listener.newConnectionHandler = { $0.start(queue: .global()) }
listener.start(queue: .global())
_ = ready.wait(timeout: .now() + 5)
let port = listener.port!

func attempt(_ host: String, _ port: NWEndpoint.Port, guarded: Bool) -> String {
    let parameters = NWParameters.tcp
    if guarded { parameters.prohibitedInterfaceTypes = [.loopback] }
    let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    let done = DispatchSemaphore(value: 0)
    let result = NSLock()
    var state = "timeout"
    connection.stateUpdateHandler = { update in
        let text: String? =
            switch update {
            case .ready: "ready via \(connection.currentPath?.availableInterfaces.first?.name ?? "?")"
            case .failed(let error): "failed \(error)"
            case .waiting(let error): "waiting \(error)"
            default: nil
            }
        if let text {
            result.withLock { state = text }
            done.signal()
        }
    }
    connection.start(queue: .global())
    _ = done.wait(timeout: .now() + 5)
    connection.cancel()
    return result.withLock { state }
}

for target in ["127.0.0.1", "::1", "0.0.0.0", "::"] + arguments {
    for guarded in [false, true] {
        print(target, guarded ? "guarded" : "plain", attempt(target, port, guarded: guarded))
    }
}
for guarded in [false, true] {
    print("1.1.1.1:443", guarded ? "guarded" : "plain", attempt("1.1.1.1", 443, guarded: guarded))
}
listener.cancel()

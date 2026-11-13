import Foundation
import MetalProbeCore

do {
    var output = try MetalProbe.measure().json()
    output.append(0x0A)
    FileHandle.standardOutput.write(output)
} catch {
    FileHandle.standardError.write(Data("osmates-metal-probe: \(error)\n".utf8))
    exit(1)
}

import Foundation
import Metal

public enum ProbeError: Error, Equatable, CustomStringConvertible {
    case noDevice
    case unavailable(String)
    case failed(String)
    case wrongResult(String)

    public var description: String {
        switch self {
        case .noDevice: "this system has no Metal device"
        case .unavailable(let what): "Metal gave no \(what)"
        case .failed(let what): what
        case .wrongResult(let what): "the GPU computed a wrong result: \(what)"
        }
    }
}

public enum MetalProbe {
    public static func measure(samples: Int = 20, warmUps: Int = 2) throws -> MetalReport {
        guard let device = MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first else {
            throw ProbeError.noDevice
        }
        guard let queue = device.makeCommandQueue() else { throw ProbeError.unavailable("command queue") }
        return MetalReport(
            operatingSystem: try .current(),
            device: DeviceFacts(device),
            compute: try ComputeBenchmark.run(on: queue, samples: samples, warmUps: warmUps),
            render: try RenderBenchmark.run(on: queue, samples: samples, warmUps: warmUps))
    }

    static func library(_ source: String, on device: any MTLDevice) throws -> any MTLLibrary {
        do {
            return try device.makeLibrary(source: source, options: nil)
        } catch {
            throw ProbeError.failed("the shaders did not compile: \(error.localizedDescription)")
        }
    }

    // From commit to completion on the CPU's clock, and the GPU's own span when the device gives one.
    static func timed(_ buffer: any MTLCommandBuffer) throws -> Timing {
        let start = ContinuousClock.now
        buffer.commit()
        buffer.waitUntilCompleted()
        let wall = start.duration(to: .now)
        guard buffer.status == .completed else {
            throw ProbeError.failed(
                "a command buffer ended \(buffer.status.rawValue): \(buffer.error?.localizedDescription ?? "no error")")
        }
        let gpu =
            buffer.gpuStartTime > 0 && buffer.gpuEndTime > buffer.gpuStartTime
            ? (buffer.gpuEndTime - buffer.gpuStartTime) * 1000 : nil
        return Timing(wallMilliseconds: microseconds(milliseconds(wall)), gpuMilliseconds: gpu.map(microseconds))
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func microseconds(_ milliseconds: Double) -> Double {
        (milliseconds * 1000).rounded() / 1000
    }
}

extension OperatingSystem {
    static func current() throws -> OperatingSystem {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else {
            throw ProbeError.failed("sysctl gave no kern.osversion")
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else {
            throw ProbeError.failed("sysctl gave no kern.osversion")
        }
        return OperatingSystem(
            version: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            build: String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
    }
}

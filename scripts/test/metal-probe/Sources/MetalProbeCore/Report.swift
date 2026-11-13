import Foundation

// What the probe prints. benchmark.py's metal_report reads exactly these keys.
public struct MetalReport: Codable, Equatable, Sendable {
    public var operatingSystem: OperatingSystem
    public var device: DeviceFacts
    public var compute: ComputeResult
    public var render: RenderResult

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

public struct OperatingSystem: Codable, Equatable, Sendable {
    public var version: String
    public var build: String
}

public struct DeviceFacts: Codable, Equatable, Sendable {
    public var name: String
    public var families: [String]
    public var argumentBuffersTier: Int
    public var raytracing: Bool
    public var maxBufferLength: Int
    public var maxThreadgroupMemoryLength: Int
    public var hasUnifiedMemory: Bool
    public var recommendedMaxWorkingSetSize: UInt64
}

public struct Timing: Codable, Equatable, Sendable {
    public var wallMilliseconds: Double
    public var gpuMilliseconds: Double?

    public init(wallMilliseconds: Double, gpuMilliseconds: Double?) {
        self.wallMilliseconds = wallMilliseconds
        self.gpuMilliseconds = gpuMilliseconds
    }

    // A device without GPU timestamps says so with null, so every sample has the same keys.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wallMilliseconds, forKey: .wallMilliseconds)
        try container.encode(gpuMilliseconds, forKey: .gpuMilliseconds)
    }
}

public struct ComputeResult: Codable, Equatable, Sendable {
    public var threads: Int
    public var floatOperations: Int
    public var samples: [Timing]
}

public struct RenderResult: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var layers: Int
    public var samples: [Timing]
}

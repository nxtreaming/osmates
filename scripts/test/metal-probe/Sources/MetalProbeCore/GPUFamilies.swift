import Metal

public enum GPUFamilies {
    // By raw value: the macOS 27 SDK deprecates the Mac and Common cases, and devices still answer them.
    public static let all: [(name: String, rawValue: Int)] =
        (1...11).map { ("apple\($0)", 1000 + $0) } + [
            ("mac1", 2001), ("mac2", 2002),
            ("common1", 3001), ("common2", 3002), ("common3", 3003),
            ("metal3", 5001), ("metal4", 5002),
        ]

    public static func supported(by device: any MTLDevice) -> [String] {
        all.compactMap { family in
            guard let value = MTLGPUFamily(rawValue: family.rawValue), device.supportsFamily(value) else { return nil }
            return family.name
        }
    }
}

extension DeviceFacts {
    public init(_ device: any MTLDevice) {
        self.init(
            name: device.name,
            families: GPUFamilies.supported(by: device),
            argumentBuffersTier: device.argumentBuffersSupport == .tier2 ? 2 : 1,
            raytracing: device.supportsRaytracing,
            maxBufferLength: device.maxBufferLength,
            maxThreadgroupMemoryLength: device.maxThreadgroupMemoryLength,
            hasUnifiedMemory: device.hasUnifiedMemory,
            recommendedMaxWorkingSetSize: device.recommendedMaxWorkingSetSize)
    }
}

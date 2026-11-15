import Metal
import OSMatesApplication
import OSMatesDomain

// Metal's minimum linear texture alignment for each format of a Windows guest's surfaces, for osmatesd's limits and
// the worker's engine (ADR-0193).
public struct MetalLinearTextures: LinearTextureSupport {
    public static let surfaceFormats: [(name: String, format: MTLPixelFormat)] = [
        ("B8G8R8A8", .bgra8Unorm), ("R8G8B8A8", .rgba8Unorm), ("R10G10B10A2", .rgb10a2Unorm),
        ("R16G16B16A16 float", .rgba16Float),
    ]

    public init() {}

    // None on a Mac whose Metal has no GPU, where no renderer starts either.
    public var alignments: [LinearTextureAlignment] {
        MTLCreateSystemDefaultDevice().map(Self.alignments(of:)) ?? []
    }

    public static func alignments(of device: any MTLDevice) -> [LinearTextureAlignment] {
        surfaceFormats.map {
            LinearTextureAlignment(format: $0.name, bytes: device.minimumLinearTextureAlignment(for: $0.format))
        }
    }
}

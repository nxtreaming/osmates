import OSMatesApplication
import OSMatesDomain

// A GPU that aligns the rows of a Windows guest's surface formats to 16 bytes, as every Mac measured so far, or one
// format otherwise.
public struct FakeLinearTextureSupport: LinearTextureSupport {
    public static let formats = ["B8G8R8A8", "R8G8B8A8", "R10G10B10A2", "R16G16B16A16 float"]

    public var alignments: [LinearTextureAlignment]

    public init(alignments: [LinearTextureAlignment]) {
        self.alignments = alignments
    }

    public init(aligning format: String? = nil, to bytes: Int = LinearTextureAlignment.windowsSurfaceRows) {
        alignments = Self.formats.map {
            LinearTextureAlignment(format: $0, bytes: $0 == format ? bytes : LinearTextureAlignment.windowsSurfaceRows)
        }
    }
}

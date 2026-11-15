import Metal
import OSMatesDomain
import OSMatesPlatform
import Testing

// KosmicKrisp pads a linear image's rows to Metal's alignment, and a Windows guest's kernel driver pads its surfaces'
// rows to 16 bytes; any other alignment would skew them in every process that opens one, so the engine keeps such a
// guest on the 2D GPU there (ADR-0166, ADR-0193).
@Suite(.timeLimit(.minutes(1)))
struct LinearTextureAlignmentTests {
    // KosmicKrisp's Metal.
    static let hasMetal4 = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true

    @Test(.enabled(if: hasMetal4)) func rowsOfDisplayFormatsAlignTo16Bytes() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let alignments = MetalLinearTextures.alignments(of: device)

        #expect(alignments.map(\.format) == ["B8G8R8A8", "R8G8B8A8", "R10G10B10A2", "R16G16B16A16 float"])
        #expect(alignments.allSatisfy { $0.bytes == 16 }, "\(alignments)")
        #expect(MetalLinearTextures().alignments == alignments)
        #expect(LinearTextureAlignment.notMatchingWindowsSurfaces(alignments) == nil)
    }
}

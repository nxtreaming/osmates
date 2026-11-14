import Metal
import Testing

// KosmicKrisp pads a linear image's rows to this alignment, and a Windows guest's kernel driver pads its surfaces' rows
// to 16 bytes; a GPU that asks for more would skew them in every process that opens one (ADR-0166).
@Suite(.timeLimit(.minutes(1)))
struct LinearTextureAlignmentTests {
    @Test(
        .enabled(if: KosmicKrispFeatureTests.hasMetal4),
        arguments: [MTLPixelFormat.bgra8Unorm, .rgba8Unorm, .rgb10a2Unorm, .rgba16Float])
    func rowsOfDisplayFormatsAlignTo16Bytes(_ format: MTLPixelFormat) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())

        #expect(device.minimumLinearTextureAlignment(for: format) == 16)
    }
}

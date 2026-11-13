import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import OSMatesDomain
import Testing

@testable import OSMatesVideo

// A camera's frames as the guest's stream takes them (ADR-0198): YUY2's pixels row after row, MJPEG's one JPEG each,
// at the stream's size, the picture letterboxed.
@Suite(.timeLimit(.minutes(1))) struct CameraFrameConverterTests {
    static func stream(_ format: CameraStream.Format, _ width: Int, _ height: Int) -> CameraStream {
        CameraStream(format: format, width: width, height: height, framesPerSecond: 30)
    }

    // Y of pixel (x, y) in a YUY2 frame: Y0 Cb Y1 Cr for each pair of pixels.
    static func luma(_ frame: Data, width: Int, x: Int, y: Int) -> UInt8 {
        frame[frame.startIndex + y * width * 2 + x * 2]
    }

    @Test func givesYUY2RowAfterRowAtTheStreamsSize() throws {
        let converter = try CameraFrameConverter(stream: Self.stream(.yuy2, 640, 360))
        defer { converter.invalidate() }
        let picture = try #require(CameraTestPattern.halves(width: 1280, height: 720))
        let frame = try #require(converter.convert(picture))
        #expect(frame.count == 640 * 360 * 2)
        #expect(abs(Int(Self.luma(frame, width: 640, x: 100, y: 180)) - 235) <= 4)
        #expect(abs(Int(Self.luma(frame, width: 640, x: 540, y: 180)) - 16) <= 4)
        // Cb and Cr of a gray picture sit at the middle.
        #expect(abs(Int(frame[frame.startIndex + 180 * 1280 + 201]) - 128) <= 4)
    }

    // A wide picture in a 4:3 frame gets black bars above and below rather than a stretch.
    @Test func letterboxesAnotherShape() throws {
        let converter = try CameraFrameConverter(stream: Self.stream(.yuy2, 640, 480))
        defer { converter.invalidate() }
        let picture = try #require(CameraTestPattern.halves(width: 1280, height: 720))
        let frame = try #require(converter.convert(picture))
        #expect(abs(Int(Self.luma(frame, width: 640, x: 100, y: 10)) - 16) <= 4)
        #expect(abs(Int(Self.luma(frame, width: 640, x: 100, y: 240)) - 235) <= 4)
    }

    @Test func givesOneJPEGAFrameThatDecodesAtTheStreamsSize() throws {
        let stream = Self.stream(.mjpeg, 1280, 720)
        let converter = try CameraFrameConverter(stream: stream)
        defer { converter.invalidate() }
        let picture = try #require(CameraTestPattern.halves(width: 1920, height: 1080))
        let frame = try #require(converter.convert(picture))
        #expect(frame.prefix(2) == Data([0xFF, 0xD8]) && frame.suffix(2) == Data([0xFF, 0xD9]))
        // Well within the 2 bytes a pixel the device offers.
        #expect(frame.count < stream.width * stream.height)
        let source = try #require(CGImageSourceCreateWithData(frame as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 1280 && image.height == 720)
    }

    @Test func makesBlackFramesWithoutACamera() throws {
        let yuy2 = try CameraFrameConverter(stream: Self.stream(.yuy2, 640, 480))
        defer { yuy2.invalidate() }
        let black = try #require(yuy2.blank())
        #expect(black.count == 640 * 480 * 2)
        #expect(abs(Int(Self.luma(black, width: 640, x: 320, y: 240)) - 16) <= 2)
        let mjpeg = try CameraFrameConverter(stream: Self.stream(.mjpeg, 640, 360))
        defer { mjpeg.invalidate() }
        let jpeg = try #require(mjpeg.blank())
        #expect(jpeg.prefix(2) == Data([0xFF, 0xD8]))
    }

    @Test func convertsNothingOnceInvalidated() throws {
        let converter = try CameraFrameConverter(stream: Self.stream(.yuy2, 640, 360))
        converter.invalidate()
        #expect(converter.blank() == nil)
    }
}

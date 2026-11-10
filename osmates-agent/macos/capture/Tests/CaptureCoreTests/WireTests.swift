import CoreGraphics
import Foundation
import Testing

@testable import CaptureCore

@Suite struct WireTests {
    @Test func messagesAreLaidOutAsTheHostReadsThem() {
        let format = Wire.formatMessage(size: Size(width: 2880, height: 1800), mode: Size(width: 5120, height: 3200))
        #expect(
            [UInt8](format) == [
                1, 0, 0, 0, 13, 0x0b, 0x40, 0x07, 0x08, 0x14, 0x00, 0x0c, 0x80, 0x34, 0x32, 0x30, 0x76, 3,
            ])
        #expect([UInt8](Wire.heldMessage(.locked)) == [4, 0, 0, 0, 1, 6])
        #expect(
            [UInt8](Wire.endMessage(sequence: 3, isFull: true, token: 1)) == [
                3, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0, 0, 3, 1, 0, 0, 0, 0, 0, 0, 0, 1,
            ])
        #expect(
            [UInt8](Wire.rectHeader(Rect(x: 32, y: 64, width: 2, height: 2), bytes: 6)) == [
                2, 0, 0, 0, 14, 0, 32, 0, 64, 0, 2, 0, 2,
            ])
    }

    @Test func workerMessagesAreStrict() throws {
        func read(_ bytes: [UInt8]) throws(WorkerMessageError) -> WorkerMessage? {
            var reader = WorkerMessageReader()
            reader.append(Data(bytes))
            return try reader.next()
        }
        #expect(try read([0x41, 0, 0, 0, 1, 2]) == .want(2))
        #expect(try read([0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 7]) == .full(7))
        #expect(try read([0x41, 0, 0]) == nil)
        for refused: [UInt8] in [
            [0x41, 0, 0, 0, 1, 3], [0x41, 0, 0, 0, 2, 1, 1], [0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0],
            [0x01, 0, 0, 0, 0], [0x42, 0xff, 0xff, 0xff, 0xff],
        ] {
            #expect(throws: WorkerMessageError.self, "\(refused)") { try read(refused) }
        }
        var reader = WorkerMessageReader()
        reader.append(Data([0x41, 0, 0, 0]))
        #expect(try reader.next() == nil)
        reader.append(Data([1, 1, 0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 1, 0]))
        #expect(try reader.next() == .want(1))
        #expect(try reader.next() == .full(256))
        #expect(try reader.next() == nil)
    }

    @Test func aRectsPixelsAreItsYRowsThenItsCbCrRows() throws {
        let size = Size(width: 8, height: 4)
        let luma = (0..<64).map { UInt8($0) }
        let chroma = (0..<32).map { UInt8(200 + $0) }
        let pixels = try luma.withUnsafeBytes { luma in
            try chroma.withUnsafeBytes { chroma in
                let planes = try #require(
                    Planes(size: size, luma: luma, lumaStride: 16, chroma: chroma, chromaStride: 16))
                return planes.pixels(of: Rect(x: 2, y: 2, width: 4, height: 2))
            }
        }
        #expect([UInt8](pixels) == [34, 35, 36, 37, 50, 51, 52, 53, 218, 219, 220, 221])
        luma.withUnsafeBytes { luma in
            chroma.withUnsafeBytes { chroma in
                #expect(
                    Planes(
                        size: Size(width: 8, height: 8), luma: luma, lumaStride: 16, chroma: chroma, chromaStride: 16)
                        == nil)
            }
        }
    }

    @Test func theLockScreenIsLoginwindowsCoveringWindowAtTheShieldingLevel() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let shield = 2_147_483_628
        let lock = ScreenWindow(owner: "loginwindow", layer: shield, frame: display)
        #expect(isLockScreen([lock], display: display, shieldingLevel: shield))
        #expect(
            !isLockScreen(
                [ScreenWindow(owner: "Finder", layer: shield, frame: display)], display: display, shieldingLevel: shield
            ))
        #expect(
            !isLockScreen(
                [ScreenWindow(owner: "loginwindow", layer: 0, frame: display)], display: display, shieldingLevel: shield
            ))
        #expect(
            !isLockScreen(
                [ScreenWindow(owner: "loginwindow", layer: shield, frame: CGRect(x: 0, y: 0, width: 400, height: 300))],
                display: display, shieldingLevel: shield))
    }
}

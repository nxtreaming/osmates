import Testing

// How the desktop rows match what OCR read with what they look for.
struct ScreenTextMatchTests {
    typealias Desktop = IntegrationTests.LinuxDesktop

    @Test func foldsTheGlyphsOCRConfusesAndCase() {
        #expect(Desktop.ocrGlyphs("Ix03 click and type").contains(Desktop.ocrGlyphs("lx03 click and type")))
        #expect(Desktop.ocrGlyphs("LX03") == Desktop.ocrGlyphs("1x03"))
        #expect(!Desktop.ocrGlyphs("lx03").contains(Desktop.ocrGlyphs("lx08")))
    }

    @Test func clicksAWholeWordOnly() {
        let ok = Desktop.ocrGlyphs("OK")
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Look here")) == nil)
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Cancel OK")) != nil)
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Book: OK")) != nil, "the second one stands alone")
        #expect(Desktop.wordRange(of: "osmates", in: "osmates 10:42") != nil)
    }
}

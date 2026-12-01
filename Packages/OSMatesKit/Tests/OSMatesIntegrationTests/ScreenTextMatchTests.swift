import Testing

// How the desktop rows match what OCR read with what they look for.
struct ScreenTextMatchTests {
    typealias Desktop = IntegrationTests.LinuxDesktop

    @Test func foldsTheGlyphsOCRConfusesAndCase() {
        #expect(Desktop.ocrGlyphs("Iab3 click and type").contains(Desktop.ocrGlyphs("lab3 click and type")))
        #expect(Desktop.ocrGlyphs("LAB3") == Desktop.ocrGlyphs("1ab3"))
        #expect(!Desktop.ocrGlyphs("lab3").contains(Desktop.ocrGlyphs("lab8")))
    }

    @Test func clicksAWholeWordOnly() {
        let ok = Desktop.ocrGlyphs("OK")
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Look here")) == nil)
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Cancel OK")) != nil)
        #expect(Desktop.wordRange(of: ok, in: Desktop.ocrGlyphs("Book: OK")) != nil, "the second one stands alone")
        #expect(Desktop.wordRange(of: "osmates", in: "osmates 10:42") != nil)
    }
}

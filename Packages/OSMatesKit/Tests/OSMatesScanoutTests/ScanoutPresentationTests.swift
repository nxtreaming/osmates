import AppKit
import Foundation
import Metal
import OSMatesGPU
import OSMatesTesting
import QuartzCore
import Testing

@testable import OSMatesScanout

// The layer follows the format of what the scanout shows: 8-bit in sRGB as before, 16-bit floating point as scRGB and
// 10-bit as BT.2100 PQ, in EDR only for a machine with HDR (ADR-0206).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScanoutPresentationTests {
    static let range = EDID.HighDynamicRange.standard

    @Test func eightBitScanoutsStayInSRGB() {
        for format: UInt32? in [nil, 1, 2, 3, 4, 67, 68, 121, 134] {
            #expect(ScanoutPresentation.of(format: format, highDynamicRange: Self.range) == .standard)
            #expect(ScanoutPresentation.of(format: format, highDynamicRange: nil) == .standard)
        }
        #expect(ScanoutPresentation.standard.pixelFormat == .bgra8Unorm)
        #expect(
            ScanoutPresentation.standard.colorSpace == .sRGB && !ScanoutPresentation.standard.wantsExtendedDynamicRange)
    }

    // Windows composes HDR in scRGB, where 1 is 80 cd/m²; the system tone maps the EDID's mastering range into the
    // screen's headroom.
    @Test func aHalfFloatScanoutIsSCRGBInEDR() throws {
        for format: UInt32 in [94, 236] {
            let presentation = ScanoutPresentation.of(format: format, highDynamicRange: Self.range)
            #expect(presentation.pixelFormat == .rgba16Float && presentation.colorSpace == .extendedLinearSRGB)
            #expect(presentation.wantsExtendedDynamicRange)
            let toneMapping = try #require(presentation.toneMapping)
            #expect(toneMapping.opticalOutputScale == 80)
            #expect(abs(toneMapping.maximumNits - 993.49) < 0.01 && toneMapping.minimumNits < 0.001)
            #expect(toneMapping.minimumNits > 0)
        }
        let sdr = ScanoutPresentation.of(format: 94, highDynamicRange: nil)
        #expect(sdr.pixelFormat == .rgba16Float && sdr.colorSpace == .extendedLinearSRGB)
        #expect(!sdr.wantsExtendedDynamicRange && sdr.toneMapping == nil, "clipped to SDR without HDR")
    }

    @Test func aTenBitScanoutIsPQWithHDR() {
        for (format, pixelFormat): (UInt32, MTLPixelFormat) in [
            (8, .rgb10a2Unorm), (308, .rgb10a2Unorm), (131, .bgr10a2Unorm), (233, .bgr10a2Unorm),
        ] {
            let hdr = ScanoutPresentation.of(format: format, highDynamicRange: Self.range)
            #expect(hdr.pixelFormat == pixelFormat && hdr.colorSpace == .itur2100PQ && hdr.wantsExtendedDynamicRange)
            #expect(hdr.toneMapping == nil, "PQ is absolute; macOS maps it")
            let sdr = ScanoutPresentation.of(format: format, highDynamicRange: nil)
            #expect(sdr.pixelFormat == pixelFormat && sdr.colorSpace == .sRGB && !sdr.wantsExtendedDynamicRange)
        }
    }

    // CAMetalLayer takes each choice as Apple's EDR articles set it up.
    @Test func theMetalLayerTakesThePresentation() {
        let layer = CAMetalLayer.scanout(on: MTLCreateSystemDefaultDevice())
        layer.show(.of(format: 94, highDynamicRange: Self.range))
        #expect(layer.pixelFormat == .rgba16Float && layer.wantsExtendedDynamicRangeContent)
        #expect(layer.colorspace?.name == CGColorSpace.extendedLinearSRGB && layer.edrMetadata != nil)
        layer.show(.of(format: 131, highDynamicRange: Self.range))
        #expect(layer.pixelFormat == .bgr10a2Unorm && layer.colorspace?.name == CGColorSpace.itur_2100_PQ)
        #expect(layer.edrMetadata == nil)
        layer.show(.standard)
        #expect(layer.pixelFormat == .bgra8Unorm && !layer.wantsExtendedDynamicRangeContent)
        #expect(layer.colorspace?.name == CGColorSpace.sRGB)
    }

    // The presenter sets the layer before it takes the drawable the frame goes to, and again only when the scanout's
    // format changes.
    @Test func thePresenterSetsTheLayerBeforeTheDrawable() async throws {
        let source = FakeScanoutSource()
        source.update {
            $0.format = 94
            $0.highDynamicRange = true
        }
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 64, height: 48)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        #expect(layer.presentations == [.of(format: 94, highDynamicRange: Self.range)])
        #expect(layer.drawables.first?.texture.pixelFormat == .rgba16Float)
        try await eventually { presenter.presented == 1 }
        source.draw()
        presenter.tick()
        try await eventually { presenter.presented == 2 }
        #expect(layer.presentations.count == 1, "the same format")
        source.update { $0.format = 1 }
        source.draw()
        presenter.tick()
        #expect(layer.presentations.last == .standard && layer.drawables.last?.texture.pixelFormat == .bgra8Unorm)
    }

    // An 8-bit scanout leaves the layer as it was made.
    @Test func anSDRMachineNeverChangesTheLayer() async throws {
        let source = FakeScanoutSource()
        let layer = FakeScanoutLayer(device: source.metalDevice)
        layer.drawableSize = CGSize(width: 64, height: 48)
        let presenter = ScanoutPresenter(source: source, layer: layer)
        presenter.tick()
        try await eventually { presenter.presented == 1 }
        #expect(layer.presentations.isEmpty && presenter.presentation == .standard)
    }

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }
}

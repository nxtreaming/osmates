import CoreGraphics
import Metal
import OSMatesGPU
import QuartzCore

// How a scanout's layer shows the format of the resource on it (ADR-0206). An 8-bit resource is sRGB, as before. A
// 16-bit floating-point one is scRGB, BT.709's primaries with linear values where 1 is 80 cd/m², the colour space
// Windows composes HDR in; with HDR the layer shows it in EDR, and the system tone maps the EDID's mastering range into
// the screen's headroom. A 10-bit one is BT.2100 PQ with HDR, as HDR10 sends it, and sRGB without.
public struct ScanoutPresentation: Equatable, Sendable {
    public enum ColorSpace: Equatable, Sendable {
        case sRGB
        case extendedLinearSRGB
        case itur2100PQ

        public var name: CFString {
            switch self {
            case .sRGB: CGColorSpace.sRGB
            case .extendedLinearSRGB: CGColorSpace.extendedLinearSRGB
            case .itur2100PQ: CGColorSpace.itur_2100_PQ
            }
        }
    }

    // CAEDRMetadata's HDR10 tone mapping: the mastering display's range, and the cd/m² of a value of 1.
    public struct ToneMapping: Equatable, Sendable {
        public var minimumNits: Float
        public var maximumNits: Float
        public var opticalOutputScale: Float
    }

    public var pixelFormat: MTLPixelFormat
    public var colorSpace: ColorSpace
    public var wantsExtendedDynamicRange: Bool
    public var toneMapping: ToneMapping?

    public static let standard = ScanoutPresentation(
        pixelFormat: .bgra8Unorm, colorSpace: .sRGB, wantsExtendedDynamicRange: false, toneMapping: nil)

    // Windows' nominal reference white in scRGB (Microsoft, "Use DirectX with Advanced Color").
    public static let scRGBWhiteNits: Float = 80

    // virgl's formats (virgl_hw.h): R16G16B16A16 and R16G16B16X16 floating point, R10G10B10A2, R10G10B10X2,
    // B10G10R10A2 and B10G10R10X2.
    static let halfFloatFormats: Set<UInt32> = [94, 236]
    static let tenBitRGBFormats: Set<UInt32> = [8, 308]
    static let tenBitBGRFormats: Set<UInt32> = [131, 233]

    // `format` is the scanout's virgl format, nil while it shows nothing; `range` the EDID's when the machine has HDR.
    public static func of(format: UInt32?, highDynamicRange range: EDID.HighDynamicRange?) -> ScanoutPresentation {
        guard let format else { return .standard }
        if halfFloatFormats.contains(format) {
            return ScanoutPresentation(
                pixelFormat: .rgba16Float, colorSpace: .extendedLinearSRGB, wantsExtendedDynamicRange: range != nil,
                toneMapping: range.map {
                    ToneMapping(
                        minimumNits: Float($0.minimumNits), maximumNits: Float($0.maximumNits),
                        opticalOutputScale: scRGBWhiteNits)
                })
        }
        let tenBit: MTLPixelFormat? =
            tenBitRGBFormats.contains(format) ? .rgb10a2Unorm : tenBitBGRFormats.contains(format) ? .bgr10a2Unorm : nil
        if let tenBit {
            return ScanoutPresentation(
                pixelFormat: tenBit, colorSpace: range == nil ? .sRGB : .itur2100PQ,
                wantsExtendedDynamicRange: range != nil, toneMapping: nil)
        }
        return .standard
    }
}

extension ScanoutSource {
    // What the layer should be for what the scanout shows now.
    public var presentation: ScanoutPresentation {
        .of(format: scanoutFormat, highDynamicRange: highDynamicRange ? .standard : nil)
    }
}

extension CAMetalLayer {
    // Before the next drawable, as `edrMetadata` asks.
    public func show(_ presentation: ScanoutPresentation) {
        pixelFormat = presentation.pixelFormat
        colorspace = CGColorSpace(name: presentation.colorSpace.name)
        wantsExtendedDynamicRangeContent = presentation.wantsExtendedDynamicRange
        edrMetadata = presentation.toneMapping.map {
            CAEDRMetadata.hdr10(
                minLuminance: $0.minimumNits, maxLuminance: $0.maximumNits, opticalOutputScale: $0.opticalOutputScale)
        }
    }
}

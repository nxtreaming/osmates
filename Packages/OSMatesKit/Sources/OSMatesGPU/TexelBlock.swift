import Foundation

// The texels a format stores in one block, by virgl's format numbers (virgl_hw.h).
struct TexelBlock: Equatable, Sendable {
    var width = 1
    var height = 1
    var depth = 1

    private static let astc: [(Int, Int)] = [
        (4, 4), (5, 4), (5, 5), (6, 5), (6, 6), (8, 5), (8, 6), (8, 8), (10, 5), (10, 6), (10, 8), (10, 10), (12, 10),
        (12, 12),
    ]
    private static let astc3D: [(Int, Int, Int)] = [
        (3, 3, 3), (4, 3, 3), (4, 4, 3), (4, 4, 4), (5, 4, 4), (5, 5, 4), (5, 5, 5), (6, 5, 5), (6, 6, 5), (6, 6, 6),
    ]

    init() {}

    init(width: Int, height: Int, depth: Int = 1) {
        self.width = width
        self.height = height
        self.depth = depth
    }

    // Nil for the planar YUV formats, whose planes a row's size does not tell.
    init?(format: UInt32) {
        switch format {
        case 105...116, 143...146, 226, 255...258, 269...278, 368...370:
            self.init(width: 4, height: 4)
        case 279...306:
            let (width, height) = Self.astc[Int(format - 279) % 14]
            self.init(width: width, height: height)
        case 457...470:
            let (width, height) = Self.astc[Int(format - 457)]
            self.init(width: width, height: height)
        case 348...367:
            let (width, height, depth) = Self.astc3D[Int(format - 348) / 2]
            self.init(width: width, height: height, depth: depth)
        case 395, 396:
            self.init(width: 8, height: 4)
        case 14, 15, 117, 118, 227, 228, 327, 384, 394, 398, 422, 426, 437, 438, 439:
            self.init(width: 2, height: 1)
        case 163...167, 314...316, 323...325, 399, 400, 402, 420, 421, 423...425, 433...436, 443...449, 454...456,
            471...481:
            return nil
        default:
            self.init()
        }
    }

    func across(_ texels: Int) -> Int { (texels + width - 1) / width }
    func down(_ texels: Int) -> Int { (texels + height - 1) / height }
    func deep(_ texels: Int) -> Int { (texels + depth - 1) / depth }
}

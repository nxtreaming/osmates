#if DEBUG
    import Accelerate
    import CoreGraphics

    // Clears the guest desktop's magenta from the display's image, for the app window spike (ADR-0202 point 6).
    final class KeyColour {
        static let red: UInt8 = 255
        static let green: UInt8 = 0
        static let blue: UInt8 = 255

        private var buffer = vImage_Buffer()

        deinit {
            free(buffer.data)
        }

        func key(_ image: CGImage) -> CGImage? {
            guard var input = Self.format(alpha: .first), var output = Self.format(alpha: .premultipliedFirst),
                reserve(width: image.width, height: image.height),
                vImageBuffer_InitWithCGImage(&buffer, &input, nil, image, vImage_Flags(kvImageNoAllocate))
                    == kvImageNoError,
                Self.key(buffer) == kvImageNoError
            else { return nil }
            return vImageCreateCGImageFromBuffer(&buffer, &output, nil, nil, vImage_Flags(kvImageNoFlags), nil)?
                .takeRetainedValue()
        }

        // In place, on bytes in the order B, G, R, A.
        static func key(_ buffer: vImage_Buffer) -> vImage_Error {
            // Alpha is 510 - R - B + G, zero only at the key; a post bias replaces vImage's rounding,
            // so it adds the half.
            let matrix: [Int16] = [
                256, 0, 0, -256,
                0, 256, 0, 256,
                0, 0, 256, -256,
                0, 0, 0, 0,
            ]
            let bias: [Int32] = [128, 128, 128, 510 * 256 + 128]
            let identity = (0...255).map { UInt8($0) }
            let opaque = [UInt8(0)] + [UInt8](repeating: 255, count: 255)
            // Two descriptions of the same memory, as each pass works in place.
            var source = buffer
            var destination = buffer
            let flags = vImage_Flags(kvImageNoFlags)
            var error = vImageMatrixMultiply_ARGB8888(&source, &destination, matrix, 256, nil, bias, flags)
            guard error == kvImageNoError else { return error }
            error = vImageTableLookUp_ARGB8888(&source, &destination, identity, identity, identity, opaque, flags)
            guard error == kvImageNoError else { return error }
            return vImagePremultiplyData_RGBA8888(&source, &destination, flags)
        }

        private func reserve(width: Int, height: Int) -> Bool {
            if buffer.data != nil, Int(buffer.width) == width, Int(buffer.height) == height {
                return true
            }
            free(buffer.data)
            buffer = vImage_Buffer()
            return vImageBuffer_Init(
                &buffer, vImagePixelCount(height), vImagePixelCount(width), 32, vImage_Flags(kvImageNoFlags))
                == kvImageNoError
        }

        // 32-bit little-endian pixels with alpha first: B, G, R, A in memory.
        static func format(alpha: CGImageAlphaInfo) -> vImage_CGImageFormat? {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            return vImage_CGImageFormat(
                bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        }
    }
#endif

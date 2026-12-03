import Foundation

// The 8 bytes every PNG starts with (PNG, third edition, 5.2), which a decoder checks before ImageIO reads bytes from a
// guest or a file where macOS has no allow list of image types for one call, before macOS 27 (ADR-0221).
public enum PNGSignature {
    public static let bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func starts(_ data: Data) -> Bool {
        data.starts(with: bytes)
    }
}

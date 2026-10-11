import Foundation
import OSMatesDomain

// No message carries more than one chunk, so a part moves as chunks, several at a time, as files do (ADR-0045).
extension VirtualMachineService {
    // At most `limit` bytes of a part, every chunk of the one part the state names, by its digest.
    public func readClipboard(
        _ part: ClipboardPart, of state: GuestClipboardState, in id: VirtualMachineID, limit: Int = .max
    ) async throws -> Data {
        let chunk = ClipboardLimits.maximumChunk
        let first = try await readClipboard(
            part, sequence: state.sequence, offset: 0, length: min(chunk, max(1, limit)), in: id)
        let total = Int(min(first.total, UInt64(max(0, limit))))
        guard first.total <= Self.largest(part), first.digest == state.digest(of: part),
            first.data.count == min(chunk, max(1, limit), total)
        else {
            throw ServiceError.controlFailed("The worker sent a part of the clipboard that is not the one asked for.")
        }
        var data = Data(first.data.prefix(total))
        data += try await ChunkPipeline.read(from: chunk, to: total, by: chunk) { offset, length in
            let piece = try await readClipboard(
                part, sequence: state.sequence, offset: UInt64(offset), length: length, in: id)
            guard piece.total == first.total, piece.digest == first.digest, piece.data.count == length else {
                throw ServiceError.clipboardChanged
            }
            return piece.data
        }
        guard data.count == total else {
            throw ServiceError.controlFailed("The worker sent \(data.count) of the part's \(total) bytes.")
        }
        return data
    }

    public func setClipboard(
        _ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool, in id: VirtualMachineID
    ) async throws -> UInt64 {
        let text = content.text.map { Data($0.utf8) }
        let png = content.image?.png
        let staged = (text ?? Data()) + (png ?? Data())
        let stage = UInt64.random(in: 1...UInt64.max)
        let total = UInt64(staged.count)
        try await ChunkPipeline.write(staged, by: ClipboardLimits.maximumChunk) { offset, piece in
            try await stageClipboard(stage: stage, offset: UInt64(offset), total: total, data: piece, in: id)
        }
        let set = ClipboardSet(
            stage: staged.isEmpty ? nil : stage,
            text: text.map { ClipboardRange(offset: 0, length: UInt64($0.count)) },
            png: png.map { ClipboardRange(offset: UInt64(text?.count ?? 0), length: UInt64($0.count)) },
            files: content.files, origin: origin, isConcealed: concealed)
        return try await setClipboard(set, in: id)
    }

    // A PNG of the largest image is barely larger than its pixels.
    private static func largest(_ part: ClipboardPart) -> UInt64 {
        switch part {
        case .text: UInt64(ClipboardLimits.maximumText)
        case .image: UInt64(ClipboardLimits.maximumPixelBytes + (1 << 20))
        case .files: UInt64(ClipboardLimits.maximumFileList)
        }
    }
}

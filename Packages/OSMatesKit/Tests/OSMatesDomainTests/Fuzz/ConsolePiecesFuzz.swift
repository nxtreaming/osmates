import Foundation

@testable import OSMatesDomain

extension ConsoleReport where Self: Equatable {
    // The console's bytes as osmatesd reads them, on from the last read: in one piece, and in two split where the
    // first byte says, which must read the same.
    static func readInPieces(_ bytes: UnsafeRawBufferPointer, target: String) -> Self {
        let console = Data(bytes)
        let split = console.first.map { console.count * Int($0) / 255 } ?? 0
        var whole = ConsoleReading<Self>()
        whole.read(ConsolePiece(offset: 0, bytes: console))
        whole.end()
        var pieces = ConsoleReading<Self>()
        pieces.read(ConsolePiece(offset: 0, bytes: console.prefix(split)))
        pieces.read(ConsolePiece(offset: UInt64(split), bytes: console.dropFirst(split)))
        pieces.end()
        if pieces.report != whole.report {
            fatalError("\(target): a console split at byte \(split) reads otherwise")
        }
        return whole.report
    }
}

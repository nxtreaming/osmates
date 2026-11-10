// The pending changes: a bit per 32-pixel cell of the image. A frame goes as runs of dirty cells per grid row while
// there are at most 512, else one span per grid row, and a full frame as bands of whole rows of at most 4 MiB, the rule
// every source of the guest agent sends by (ADR-0174 point 4).
public struct Grid: Hashable, Sendable {
    public let size: Size
    private let columns: Int
    private let rows: Int
    private var cells: [Bool]

    public init(_ size: Size) {
        self.size = size
        columns = (size.width + Wire.cell - 1) / Wire.cell
        rows = (size.height + Wire.cell - 1) / Wire.cell
        cells = Array(repeating: false, count: columns * rows)
    }

    public var isEmpty: Bool { !cells.contains(true) }

    public mutating func markAll() {
        cells = Array(repeating: true, count: cells.count)
    }

    public mutating func clear() {
        cells = Array(repeating: false, count: cells.count)
    }

    // A changed area in the image's pixels, clipped to it.
    public mutating func mark(x: Int, y: Int, width: Int, height: Int) {
        let left = max(x, 0)
        let top = max(y, 0)
        let right = min(x + width, size.width)
        let bottom = min(y + height, size.height)
        guard right > left, bottom > top else { return }
        for row in (top / Wire.cell)...((bottom - 1) / Wire.cell) {
            for column in (left / Wire.cell)...((right - 1) / Wire.cell) {
                cells[row * columns + column] = true
            }
        }
    }

    private func isDirty(_ column: Int, _ row: Int) -> Bool {
        cells[row * columns + column]
    }

    // Never past 512 rects of at most 8192 x 32 pixels.
    public func rects() -> [Rect] {
        var runs: [Rect] = []
        for row in 0..<rows {
            var column = 0
            while column < columns {
                guard isDirty(column, row) else {
                    column += 1
                    continue
                }
                let start = column
                while column < columns, isDirty(column, row) {
                    column += 1
                }
                runs.append(cellRect(first: start, last: column - 1, row: row))
            }
        }
        guard runs.count > Wire.maximumRuns else { return runs }
        return (0..<rows).compactMap { row in
            guard let first = (0..<columns).first(where: { isDirty($0, row) }),
                let last = (0..<columns).last(where: { isDirty($0, row) })
            else { return nil }
            return cellRect(first: first, last: last, row: row)
        }
    }

    private func cellRect(first: Int, last: Int, row: Int) -> Rect {
        let x = first * Wire.cell
        let y = row * Wire.cell
        return Rect(
            x: x, y: y, width: min((last + 1) * Wire.cell, size.width) - x,
            height: min((row + 1) * Wire.cell, size.height) - y)
    }

    // A full frame of '420v': whole rows of at most 4 MiB a band, an even number of them.
    public static func bands(_ size: Size) -> [Rect] {
        let row = size.width * 3 / 2
        let perBand = max((Wire.maximumBand / max(row, 1)) & ~1, 2)
        return stride(from: 0, to: size.height, by: perBand).map { y in
            Rect(x: 0, y: y, width: size.width, height: min(perBand, size.height - y))
        }
    }
}

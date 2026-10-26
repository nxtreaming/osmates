// The lines two versions of a file differ in, for a unified diff: Myers' algorithm in linear space ("An O(ND)
// Difference Algorithm and Its Variations", 1986), on bytes, lines ending at LF with the LF kept. Past `maximumEdits`
// or with a side over `maximumSide` bytes the whole file is one replacement (ADR-0082 point 9).
public enum LineDiff {
    public static let maximumEdits = 10_000
    public static let maximumSide = 8 << 20
    // Each line's bytes are compared once, through a number per distinct line; the search stops past this many steps
    // along diagonals, which a pair of large and unlike files would take seconds for.
    static let maximumWork = 200_000_000

    public struct Lines: Sendable {
        public let bytes: [UInt8]
        // Each line's range in `bytes`, its LF included; the last may have none.
        public let ranges: [Range<Int>]

        public init(_ bytes: [UInt8]) {
            self.bytes = bytes
            var ranges: [Range<Int>] = []
            var start = 0
            for (index, byte) in bytes.enumerated() where byte == UInt8(ascii: "\n") {
                ranges.append(start..<index + 1)
                start = index + 1
            }
            if start < bytes.count {
                ranges.append(start..<bytes.count)
            }
            self.ranges = ranges
        }

        public var count: Int { ranges.count }

        public subscript(line: Int) -> ArraySlice<UInt8> { bytes[ranges[line]] }
    }

    public enum Line: Hashable, Sendable {
        // Indices of the old and the new version's lines.
        case context(old: Int, new: Int)
        case removed(Int)
        case added(Int)
    }

    public struct Hunk: Hashable, Sendable {
        // 0-based first lines and counts.
        public var oldStart: Int
        public var oldCount: Int
        public var newStart: Int
        public var newCount: Int
        public var lines: [Line]
    }

    // The hunks with `context` lines around each change, joined where their context would meet, as git joins them.
    public static func hunks(_ old: Lines, _ new: Lines, context: Int = 3) -> [Hunk] {
        let script = editScript(old, new)
        let changes = script.indices.filter { !script[$0].isContext }
        guard let first = changes.first else { return [] }
        // Lines of each version before each line of the script.
        var oldBefore = [0]
        var newBefore = [0]
        for line in script {
            oldBefore.append(oldBefore[oldBefore.count - 1] + (line.isOld ? 1 : 0))
            newBefore.append(newBefore[newBefore.count - 1] + (line.isNew ? 1 : 0))
        }
        var groups: [(first: Int, last: Int)] = [(first, first)]
        for change in changes.dropFirst() {
            if change - groups[groups.count - 1].last - 1 <= 2 * context {
                groups[groups.count - 1].last = change
            } else {
                groups.append((change, change))
            }
        }
        return groups.map { group in
            let start = max(0, group.first - context)
            let stop = min(script.count, group.last + 1 + context)
            return Hunk(
                oldStart: oldBefore[start], oldCount: oldBefore[stop] - oldBefore[start], newStart: newBefore[start],
                newCount: newBefore[stop] - newBefore[start], lines: Array(script[start..<stop]))
        }
    }

    // Every line of both versions in order: kept, removed or added.
    public static func editScript(_ old: Lines, _ new: Lines) -> [Line] {
        let (a, b) = numbered(old, new)
        var matches: [(Int, Int)] = []
        let fits = old.bytes.count <= maximumSide && new.bytes.count <= maximumSide
        if fits {
            var search = Search(a: a, b: b)
            if search.match(0, a.count, 0, b.count, into: &matches) == false {
                matches = []
                // Too many edits: the common start and end stay, the rest is one replacement.
                var prefix = 0
                while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
                var suffix = 0
                while suffix < a.count - prefix, suffix < b.count - prefix,
                    a[a.count - 1 - suffix] == b[b.count - 1 - suffix]
                {
                    suffix += 1
                }
                matches =
                    (0..<prefix).map { ($0, $0) }
                    + (0..<suffix).reversed().map { (a.count - 1 - $0, b.count - 1 - $0) }
            }
        }
        var script: [Line] = []
        var oldLine = 0
        var newLine = 0
        for (matchedOld, matchedNew) in matches + [(a.count, b.count)] {
            while oldLine < matchedOld {
                script.append(.removed(oldLine))
                oldLine += 1
            }
            while newLine < matchedNew {
                script.append(.added(newLine))
                newLine += 1
            }
            if matchedOld < a.count {
                script.append(.context(old: matchedOld, new: matchedNew))
                oldLine += 1
                newLine += 1
            }
        }
        return script
    }

    // The same number for the same bytes, so that lines compare as integers.
    private static func numbered(_ old: Lines, _ new: Lines) -> ([Int], [Int]) {
        var numbers: [ArraySlice<UInt8>: Int] = [:]
        let number = { (line: ArraySlice<UInt8>) -> Int in
            if let known = numbers[line] { return known }
            numbers[line] = numbers.count
            return numbers.count - 1
        }
        return ((0..<old.count).map { number(old[$0]) }, (0..<new.count).map { number(new[$0]) })
    }

    private struct Search {
        let a: [Int]
        let b: [Int]
        var edits = 0
        var work = 0
        var forward: [Int] = []
        var backward: [Int] = []

        init(a: [Int], b: [Int]) {
            self.a = a
            self.b = b
        }

        // Appends the matched pairs of a[aLow..<aHigh] and b[bLow..<bHigh] in order; false past the bounds.
        mutating func match(_ aLow: Int, _ aHigh: Int, _ bLow: Int, _ bHigh: Int, into matches: inout [(Int, Int)])
            -> Bool
        {
            var (aLow, aHigh, bLow, bHigh) = (aLow, aHigh, bLow, bHigh)
            while aLow < aHigh, bLow < bHigh, a[aLow] == b[bLow] {
                matches.append((aLow, bLow))
                aLow += 1
                bLow += 1
            }
            var suffix: [(Int, Int)] = []
            while aLow < aHigh, bLow < bHigh, a[aHigh - 1] == b[bHigh - 1] {
                aHigh -= 1
                bHigh -= 1
                suffix.append((aHigh, bHigh))
            }
            if aLow < aHigh, bLow < bHigh {
                guard let snake = middleSnake(aLow, aHigh, bLow, bHigh) else { return false }
                if edits == 0 {
                    // The first search sees the whole file's edits.
                    edits = snake.edits
                }
                guard edits <= LineDiff.maximumEdits else { return false }
                guard match(aLow, snake.x, bLow, snake.y, into: &matches) else { return false }
                for step in 0..<(snake.u - snake.x) {
                    matches.append((snake.x + step, snake.y + step))
                }
                guard match(snake.u, aHigh, snake.v, bHigh, into: &matches) else { return false }
            }
            matches += suffix.reversed()
            return true
        }

        // The snake in the middle of a shortest edit path: it starts at (x, y) and ends at (u, v).
        mutating func middleSnake(_ aLow: Int, _ aHigh: Int, _ bLow: Int, _ bHigh: Int)
            -> (x: Int, y: Int, u: Int, v: Int, edits: Int)?
        {
            let n = aHigh - aLow
            let m = bHigh - bLow
            let delta = n - m
            let odd = delta & 1 != 0
            let limit = (n + m + 1) / 2
            let offset = limit + 1
            let size = 2 * limit + 3
            if forward.count < size {
                forward = [Int](repeating: 0, count: size)
                backward = [Int](repeating: 0, count: size)
            }
            forward[offset + 1] = 0
            backward[offset + 1] = 0
            for d in 0...limit {
                if d > LineDiff.maximumEdits / 2 + 1 { return nil }
                for k in stride(from: -d, through: d, by: 2) {
                    var x =
                        k == -d || (k != d && forward[offset + k - 1] < forward[offset + k + 1])
                        ? forward[offset + k + 1] : forward[offset + k - 1] + 1
                    var y = x - k
                    let (startX, startY) = (x, y)
                    while x < n, y < m, a[aLow + x] == b[bLow + y] {
                        x += 1
                        y += 1
                    }
                    work += 1 + x - startX
                    if work > LineDiff.maximumWork { return nil }
                    forward[offset + k] = x
                    let other = delta - k
                    if odd, other >= -(d - 1), other <= d - 1, x + backward[offset + other] >= n {
                        return (aLow + startX, bLow + startY, aLow + x, bLow + y, 2 * d - 1)
                    }
                }
                for k in stride(from: -d, through: d, by: 2) {
                    var x =
                        k == -d || (k != d && backward[offset + k - 1] < backward[offset + k + 1])
                        ? backward[offset + k + 1] : backward[offset + k - 1] + 1
                    var y = x - k
                    let (startX, startY) = (x, y)
                    while x < n, y < m, a[aHigh - 1 - x] == b[bHigh - 1 - y] {
                        x += 1
                        y += 1
                    }
                    work += 1 + x - startX
                    if work > LineDiff.maximumWork { return nil }
                    backward[offset + k] = x
                    let other = delta - k
                    if !odd, other >= -d, other <= d, x + forward[offset + other] >= n {
                        return (aHigh - x, bHigh - y, aHigh - startX, bHigh - startY, 2 * d)
                    }
                }
            }
            return nil
        }
    }
}

extension LineDiff.Line {
    var isContext: Bool {
        if case .context = self { true } else { false }
    }

    var isOld: Bool {
        switch self {
        case .context, .removed: true
        case .added: false
        }
    }

    var isNew: Bool {
        switch self {
        case .context, .added: true
        case .removed: false
        }
    }
}

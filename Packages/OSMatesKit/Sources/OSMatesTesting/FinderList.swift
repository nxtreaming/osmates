import OSMatesDomain

// A row's box starts at its icon when Vision read one, so rows of one column overlap but need not share a left edge.
public enum FinderList {
    // The rightmost pair: the sidebar left of the list can have rows of the same names.
    public static func rows(named name: String, beside other: String, in lines: [ScreenText])
        -> (row: ScreenText, beside: ScreenText)?
    {
        lines.filter { $0.text == name }.flatMap { row in
            lines.filter { $0.text == other && overlap(row, $0) && abs($0.y - row.y) <= 3 * row.height }
                .map { (row: row, beside: $0) }
        }.max { $0.row.x < $1.row.x }
    }

    private static func overlap(_ first: ScreenText, _ second: ScreenText) -> Bool {
        max(first.x, second.x) < min(first.x + first.width, second.x + second.width)
    }
}

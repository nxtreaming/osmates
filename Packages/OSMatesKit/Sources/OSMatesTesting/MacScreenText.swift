import Foundation
import OSMatesDomain

// A macOS screen's lines as `vm text` reads them. Vision reads the icon in front of a name as a glyph or a letter, or
// not at all, as in '• Finder File Edit', 'A row 001' and '< > level 12', and its box takes the icon in either way.
public enum MacScreenText {
    // Each line from its first word that is not an icon, in the same box; a line of icons alone is left out.
    public static func withoutIcons(_ lines: [ScreenText]) -> [ScreenText] {
        lines.compactMap { line in
            guard let first = line.text.split(separator: " ").first(where: { !isIcon($0) }) else { return nil }
            var named = line
            named.text = String(line.text[first.startIndex...])
            return named
        }
    }

    // The menu bar, the top 4 % of the screen, starts with the frontmost app's name after the Apple menu.
    public static func frontmostApp(in lines: [ScreenText], height: Int) -> String? {
        withoutIcons(lines).filter { $0.y + $0.height <= height * 4 / 100 }.min { $0.x < $1.x }?.text
    }

    // A word of symbols, such as '•' or '<', or a single letter.
    static func isIcon(_ word: Substring) -> Bool {
        !word.contains(where: \.isNumber) && (word.count == 1 || !word.contains(where: \.isLetter))
    }
}

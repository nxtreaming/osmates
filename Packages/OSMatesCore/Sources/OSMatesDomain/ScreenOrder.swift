import Foundation

// Which of the Mac's screens shows which display in Full Screen on All Displays: Display 1 on the screen with the menu
// bar, the first `NSScreen.screens` lists, then the others left to right and top to bottom, one display each, up to
// the machine's 4. The screens past them stay the Mac's (ADR-0226).
public enum ScreenOrder {
    // `screens` has the menu bar screen first.
    public static func order(_ screens: [MacScreen]) -> [MacScreen] {
        Array(sorted(screens).prefix(DisplaySpec.counts.upperBound))
    }

    // Every screen in that order, which a screen plugged in later takes a free display by.
    public static func sorted(_ screens: [MacScreen]) -> [MacScreen] {
        guard let first = screens.first else { return [] }
        let others = screens.dropFirst().sorted { left, right in
            left.frame.x != right.frame.x ? left.frame.x < right.frame.x : left.frame.maxY > right.frame.maxY
        }
        return [first] + others
    }
}

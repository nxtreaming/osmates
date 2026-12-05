import OSMatesDomain

// The Mac's screens as Full Screen on All Displays reads them, and their changes (ADR-0226).
public protocol HostScreens: HostScreenChanges {
    // The menu bar screen first, as `NSScreen.screens` lists it.
    @MainActor var screens: [MacScreen] { get }
    // "Displays have separate Spaces" in Desktop & Dock, without which one full-screen window covers every screen.
    @MainActor var haveSeparateSpaces: Bool { get }
}

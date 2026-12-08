import OSMatesApplication

// The tests that run diskutil's image conversions take turns, one at a time across the target's suites, which
// otherwise run at once.
enum DiskUtility {
    static let turns = TurnQueue()
}

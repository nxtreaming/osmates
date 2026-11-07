import OSMatesDomain
import OSMatesInterface

// Kept until part 5 moves DeleteConfirmation's Undo Agent Session onto ConfirmationWords.
enum SnapshotText {
    static func savedFirst(_ saved: SavedBeforeRevert) -> String {
        ConfirmationWords.savedFirst(saved)
    }
}

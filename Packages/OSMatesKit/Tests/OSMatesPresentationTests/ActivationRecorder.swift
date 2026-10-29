import OSMatesPresentation

// The app's side of a window brought forward: whether OSMates is active, and each window and bounce it was asked for.
@MainActor
final class ActivationRecorder {
    var isActive = false
    private(set) var broughtForward: [LibraryModel.WindowRequest] = []
    private(set) var attentionAsked = 0

    var activation: LibraryModel.AppActivation {
        LibraryModel.AppActivation(
            isActive: { [unowned self] in isActive },
            bringForward: { [unowned self] in broughtForward.append($0) },
            askForAttention: { [unowned self] in attentionAsked += 1 })
    }
}

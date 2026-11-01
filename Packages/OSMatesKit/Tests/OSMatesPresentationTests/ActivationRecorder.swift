import OSMatesPresentation

// The app's side of a window brought forward: whether OSMates is active, and each window and bounce it was asked for.
@MainActor
final class ActivationRecorder {
    var isActive = false
    private(set) var broughtForward: [LibraryModel.WindowRequest] = []
    private(set) var attentionAsked = 0

    // The model's event task can outlive the test that made the recorder.
    var activation: LibraryModel.AppActivation {
        LibraryModel.AppActivation(
            isActive: { [weak self] in self?.isActive ?? false },
            bringForward: { [weak self] in self?.broughtForward.append($0) },
            askForAttention: { [weak self] in self?.attentionAsked += 1 })
    }
}

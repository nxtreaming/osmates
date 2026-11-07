import AppKit
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Take Snapshot's sheet on the machine window. Cancel lets it go, and so does a snapshot taken or failed; the window
// says why a failed one was not taken (ADR-0048, ADR-0079).
@MainActor
final class SnapshotSheet {
    enum Outcome {
        case taken
        case cancelled
        case failed(any Error)
    }

    let model: SnapshotSheetModel
    private let window: NSWindow
    private var done: ((Outcome) -> Void)?

    init(model: SnapshotSheetModel, machine: String, memorySize: UInt64?) {
        self.model = model
        let controller = NSHostingController(
            rootView: SnapshotSheetView(model: model, machine: machine, memorySize: memorySize, cancel: {}, take: {}))
        controller.sizingOptions = .preferredContentSize
        window = NSWindow(contentViewController: controller)
        controller.rootView = SnapshotSheetView(
            model: model, machine: machine, memorySize: memorySize, cancel: { [weak self] in self?.cancel() },
            take: { [weak self] in self?.take() })
    }

    func begin(on parent: NSWindow, done: @escaping (Outcome) -> Void) {
        self.done = done
        parent.beginSheet(window)
        Task { await model.readTakenNames() }
    }

    private func cancel() {
        guard model.canCancel else { return }
        finish(.cancelled)
    }

    private func take() {
        Task {
            do {
                if try await model.take() {
                    finish(.taken)
                }
            } catch {
                finish(.failed(error))
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        window.sheetParent?.endSheet(window)
        let done = self.done
        self.done = nil
        done?(outcome)
    }
}

import AppKit
import OSMatesApplication
import OSMatesDomain
import UniformTypeIdentifiers
import Virtualization

// The framework's view carries no files across, so this one does for a macOS guest, through its helper (ADR-0043).
@MainActor
final class FileDragMachineView: VZVirtualMachineView, NSDraggingSource, NSFilePromiseProviderDelegate {
    private let dropFiles: FileDropHandler?
    nonisolated private let dragOut: FileDragOut?
    private var leaving = Leaving.inside
    private var lastDrag: NSEvent?
    // Each drag off the view asks anew; an answer to one before is let go.
    private var asked = 0
    nonisolated private let promises = OperationQueue()

    private enum Leaving {
        case inside, asking, declined, dragging
    }

    init(dropFiles: FileDropHandler?, dragOut: FileDragOut?) {
        self.dropFiles = dropFiles
        self.dragOut = dragOut
        super.init(frame: .zero)
        if dropFiles != nil {
            registerForDraggedTypes([.fileURL])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private var displaySize: (width: Int, height: Int)? {
        guard let size = virtualMachine?.graphicsDevices.first?.displays.first?.sizeInPixels,
            size.width >= 1, size.height >= 1
        else { return nil }
        return (Int(size.width), Int(size.height))
    }

    // MARK: - The person's pointer

    override func mouseDown(with event: NSEvent) {
        leaving = .inside
        super.mouseDown(with: event)
    }

    // A button let go of off the view goes up at the display's edge, where the guest's pointer stayed.
    override func mouseUp(with event: NSEvent) {
        leaving = .inside
        super.mouseUp(with: atEdge(event) ?? event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: atEdge(event) ?? event)
        lastDrag = event
        guard leaving == .inside, dragOut != nil, !bounds.contains(convert(event.locationInWindow, from: nil)),
            let point = nearestPixel(of: event.locationInWindow)
        else { return }
        leaving = .asking
        asked += 1
        let ask = asked
        Task { await takeDrag(at: point, ask: ask) }
    }

    // The event at the nearest point of the view, for one off it.
    private func atEdge(_ event: NSEvent) -> NSEvent? {
        let location = convert(event.locationInWindow, from: nil)
        guard !bounds.contains(location), !bounds.isEmpty else { return nil }
        let inside = NSPoint(
            x: min(max(location.x, bounds.minX), bounds.maxX - 0.5),
            y: min(max(location.y, bounds.minY), bounds.maxY - 0.5))
        return moved(event, to: convert(inside, to: nil))
    }

    private func moved(_ event: NSEvent, to windowLocation: NSPoint, type: NSEvent.EventType? = nil) -> NSEvent? {
        let type = type ?? event.type
        return NSEvent.mouseEvent(
            with: type, location: windowLocation, modifierFlags: event.modifierFlags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: event.windowNumber, context: nil,
            eventNumber: event.eventNumber, clickCount: event.clickCount,
            pressure: type == .leftMouseUp ? 0 : event.pressure)
    }

    private func windowLocation(of pixel: DisplayPoint) -> NSPoint? {
        guard let size = displaySize else { return nil }
        return convert(Self.location(of: pixel, in: bounds, width: size.width, height: size.height), to: nil)
    }

    private func nearestPixel(of windowLocation: NSPoint) -> DisplayPoint? {
        guard let size = displaySize else { return nil }
        return Self.nearestPixel(
            at: convert(windowLocation, from: nil), in: bounds, width: size.width, height: size.height)
    }

    // MARK: - Files dragged off the view

    // A step aside and back, with the person's button down, so that the guest's drag finds the helper's window.
    private func nudge(at point: DisplayPoint, ask: Int) {
        guard leaving == .asking, ask == asked, let event = lastDrag else { return }
        for pixel in [FileDragOut.aside(of: point), point] {
            guard let location = windowLocation(of: pixel), let step = moved(event, to: location) else { return }
            super.mouseDragged(with: step)
        }
    }

    private func takeDrag(at point: DisplayPoint, ask: Int) async {
        guard let dragOut else { return }
        let files = await dragOut.take(point) { [weak self] in self?.nudge(at: point, ask: ask) }
        guard leaving == .asking, ask == asked else { return }
        guard !files.isEmpty, let event = lastDrag else {
            leaving = .declined
            return
        }
        // On the helper's window, which takes nothing, so that the guest's drag ends there.
        if let location = windowLocation(of: point), let up = moved(event, to: location, type: .leftMouseUp) {
            super.mouseUp(with: up)
        }
        leaving = .dragging
        let location = convert(event.locationInWindow, from: nil)
        let items = files.enumerated().map { index, file in draggingItem(file, at: location, index: index) }
        beginDraggingSession(with: items, event: event, source: self)
    }

    private func draggingItem(_ file: DraggedFile, at location: NSPoint, index: Int) -> NSDraggingItem {
        let writer: any NSPasteboardWriting
        let icon: NSImage
        switch file.source {
        case .mac(let path):
            writer = URL(filePath: path) as NSURL
            icon = NSWorkspace.shared.icon(forFile: path)
        case .guest:
            let type =
                file.isFolder
                ? UTType.folder : UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = file
            writer = provider
            icon = NSWorkspace.shared.icon(for: type)
        }
        let item = NSDraggingItem(pasteboardWriter: writer)
        let side = 64.0
        let offset = Double(min(index, 4)) * 6
        item.setDraggingFrame(
            NSRect(x: location.x - side / 2 + offset, y: location.y - side / 2 - offset, width: side, height: side),
            contents: icon)
        return item
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        leaving = .inside
    }

    // The SDK marks these main actor, but AppKit asks for the queue on a queue of File Coordination's when another
    // app takes the file; neither needs the view's state.
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String
    {
        (provider.userInfo as? DraggedFile)?.name ?? ""
    }

    nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        promises
    }

    nonisolated func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard let copy = dragOut?.copy, let file = provider.userInfo as? DraggedFile,
            case .guest(let guest) = file.source
        else {
            completionHandler(CocoaError(.fileWriteUnknown))
            return
        }
        Task {
            do {
                try await copy(guest, url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }

    // MARK: - Dropped files

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard dropFiles != nil, guestPoint(of: sender) != nil, !files(of: sender).isEmpty else { return [] }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = files(of: sender)
        guard let dropFiles, let point = guestPoint(of: sender), !files.isEmpty else { return false }
        dropFiles(files, point)
        return true
    }

    private func files(of drag: any NSDraggingInfo) -> [URL] {
        let objects = drag.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    private func guestPoint(of drag: any NSDraggingInfo) -> DisplayPoint? {
        guard let size = displaySize else { return nil }
        return Self.pixel(
            at: convert(drag.draggingLocation, from: nil), in: bounds, width: size.width, height: size.height)
    }

    // MARK: - Geometry

    // The pixel of a display of `width` by `height` at a point of the view, whose bounds show the whole display and
    // whose y grows upwards; nil off the view.
    nonisolated static func pixel(at location: CGPoint, in bounds: CGRect, width: Int, height: Int) -> DisplayPoint? {
        guard let (x, y) = position(of: location, in: bounds, width: width, height: height),
            (0..<width).contains(x), (0..<height).contains(y)
        else { return nil }
        return DisplayPoint(x: x, y: y)
    }

    // The same, or the nearest pixel at the display's edge for a point off the view.
    nonisolated static func nearestPixel(at location: CGPoint, in bounds: CGRect, width: Int, height: Int)
        -> DisplayPoint?
    {
        guard let (x, y) = position(of: location, in: bounds, width: width, height: height) else { return nil }
        return DisplayPoint(x: min(max(x, 0), width - 1), y: min(max(y, 0), height - 1))
    }

    // The centre of the pixel in the view.
    nonisolated static func location(of pixel: DisplayPoint, in bounds: CGRect, width: Int, height: Int) -> CGPoint {
        CGPoint(
            x: bounds.minX + (Double(pixel.x) + 0.5) / Double(width) * bounds.width,
            y: bounds.maxY - (Double(pixel.y) + 0.5) / Double(height) * bounds.height)
    }

    private nonisolated static func position(of location: CGPoint, in bounds: CGRect, width: Int, height: Int)
        -> (x: Int, y: Int)?
    {
        guard width > 0, height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let x = ((location.x - bounds.minX) / bounds.width * Double(width)).rounded(.down)
        let y = ((bounds.maxY - location.y) / bounds.height * Double(height)).rounded(.down)
        guard x.isFinite, y.isFinite, abs(x) < 1e9, abs(y) < 1e9 else { return nil }
        return (Int(x), Int(y))
    }
}

import AppKit
import OSMatesSeamlessWire

// What Edit > Paste hands the worker, read from the pasteboard in the action itself, as the machine window's paste does
// (ADR-0045, ADR-0249 point 11). Copied files are pasted as files: Finder puts their names and icons beside them.
public enum SeamlessPaste {
    // What password managers mark their items with (nspasteboard.org).
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    @MainActor
    public static func read(from pasteboard: NSPasteboard) -> WirePaste? {
        let concealed = pasteboard.types?.contains(concealedType) == true
        let urls =
            pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let files = urls.map(\.path).filter { !$0.isEmpty && $0.utf8.count <= WireLimits.path }
        if !files.isEmpty {
            return WirePaste(files: Array(files.prefix(WireLimits.pasteFiles)), concealed: concealed)
        }
        let text = pasteboard.string(forType: .string).flatMap { $0.utf8.count <= WireLimits.pasteText ? $0 : nil }
        let image = [NSPasteboard.PasteboardType.png, .tiff].lazy
            .compactMap { pasteboard.data(forType: $0) }
            .first { $0.count <= WireLimits.pasteImage && WirePaste.isImage($0) }
        guard text != nil || image != nil else { return nil }
        return WirePaste(text: text, image: image, concealed: concealed)
    }

    @MainActor
    public static func canRead(from pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.fileURL, .string, .png, .tiff]) != nil
    }
}

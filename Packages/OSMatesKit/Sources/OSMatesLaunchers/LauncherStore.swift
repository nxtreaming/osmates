import AppKit
import CoreServices
import Foundation
import OSMatesDomain
import OSMatesSeamlessWire
import Security

// Launchers on disk: a copy of the template `OSMates App.app` beside osmatesd for each app, in
// ~/Applications/OSMates/<machine>/<app>.app, named, with its icon, signed ad hoc and registered with LaunchServices;
// its records and its icons' pixels in the machine's bundle (ADR-0249 point 12).
public struct LauncherStore: LauncherFiles {
    public static let indexFile = "launchers.json"
    public static let iconFolder = "LauncherIcons"
    public static let templateName = "OSMates App.app"
    public static let identifierPrefix = LauncherNaming.identifierPrefix

    // ~/Applications/OSMates in osmatesd; a test's own folder in tests.
    public let root: URL
    public let template: URL
    // OSMates' own icon, which every launcher's carries over its lower trailing corner.
    public let badge: CGImage?
    // LSRegisterURL in osmatesd; nothing in tests, which leave LaunchServices alone.
    let register: @Sendable (URL) -> Void
    let openApplication: @Sendable (URL) async throws -> Void
    let codesign: URL

    public init(
        root: URL, template: URL, badge: CGImage?, register: @escaping @Sendable (URL) -> Void,
        openApplication: @escaping @Sendable (URL) async throws -> Void,
        codesign: URL = URL(filePath: "/usr/bin/codesign")
    ) {
        self.root = root
        self.template = template
        self.badge = badge
        self.register = register
        self.openApplication = openApplication
        self.codesign = codesign
    }

    // osmatesd's: the template in its Helpers folder, OSMates' icon from its app, LaunchServices, and NSWorkspace,
    // which opens a launcher without activating it.
    public static func installed(helpers: URL, application: URL) -> LauncherStore {
        let icon = NSWorkspace.shared.icon(forFile: application.path(percentEncoded: false))
        var rect = CGRect(x: 0, y: 0, width: 512, height: 512)
        return LauncherStore(
            root: FileManager.default.homeDirectoryForCurrentUser.appending(
                path: "Applications/OSMates", directoryHint: .isDirectory),
            template: helpers.appending(path: templateName, directoryHint: .isDirectory),
            badge: icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
            register: { url in _ = LSRegisterURL(url as CFURL, true) },
            openApplication: { url in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                // The guest shows the app's windows already, so the launcher does not open the app again.
                configuration.arguments = [WireKeys.shownArgument]
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            })
    }

    // A machine's folder right inside the root; nil for a name that leads anywhere else or a folder that is a link.
    func folderURL(_ name: String) -> URL? {
        guard let url = Self.entry(name, in: root) else { return nil }
        let type = (try? FileManager.default.attributesOfItem(atPath: Self.plainPath(url)))?[.type]
        return type as? FileAttributeType == .typeSymbolicLink ? nil : url
    }

    // A launcher right inside its machine's folder.
    func bundleURL(_ file: String, in folder: String) -> URL? {
        folderURL(folder).flatMap { Self.entry(file + ".app", in: $0) }
    }

    static func entry(_ name: String, in parent: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { return nil }
        let url = parent.appending(path: name, directoryHint: .isDirectory)
        guard plainPath(url.deletingLastPathComponent()) == plainPath(parent) else { return nil }
        return url
    }

    static func plainPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    // The machine a launcher's Info.plist names; nil for a bundle that is not a launcher.
    static func machine(of bundle: URL) -> String? {
        guard let data = try? Data(contentsOf: bundle.appending(path: "Contents/Info.plist")),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let identifier = info["CFBundleIdentifier"] as? String, identifier.hasPrefix(identifierPrefix)
        else { return nil }
        return info[WireKeys.machineInfoKey] as? String
    }

    // Nothing there, or the machine's own launcher.
    func isFree(_ bundle: URL, for machine: VirtualMachineID) -> Bool {
        !FileManager.default.fileExists(atPath: Self.plainPath(bundle))
            || Self.machine(of: bundle) == machine.description
    }

    // MARK: - Records and icons in the machine's bundle

    public func index(in bundle: URL) -> LauncherIndex? {
        guard let data = try? Data(contentsOf: bundle.appending(path: Self.indexFile)) else { return nil }
        return try? JSONDecoder().decode(LauncherIndex.self, from: data)
    }

    public func saveIndex(_ index: LauncherIndex?, in bundle: URL) throws {
        let file = bundle.appending(path: Self.indexFile)
        guard let index else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(index).write(to: file, options: .atomic)
    }

    func icons(of bundle: URL) -> URL {
        bundle.appending(path: Self.iconFolder, directoryHint: .isDirectory)
    }

    public func icons(in bundle: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: icons(of: bundle).path)) ?? []
        return Set(names.filter { $0.isASCIIHex(count: 64, allowingUppercase: false) })
    }

    // Pixels of another size are not an icon osmatesd kept.
    public func icon(_ hash: String, in bundle: URL) -> Data? {
        guard hash.isASCIIHex(count: 64, allowingUppercase: false),
            let pixels = try? Data(contentsOf: icons(of: bundle).appending(path: hash)),
            pixels.count == LauncherIcon.side * LauncherIcon.side * 4
        else { return nil }
        return pixels
    }

    public func saveIcon(_ pixels: Data, hash: String, in bundle: URL) throws {
        guard hash.isASCIIHex(count: 64, allowingUppercase: false) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(at: icons(of: bundle), withIntermediateDirectories: true)
        try pixels.write(to: icons(of: bundle).appending(path: hash), options: .atomic)
    }

    public func keepIcons(_ hashes: Set<String>, in bundle: URL) {
        let folder = icons(of: bundle)
        for name in icons(in: bundle) where !hashes.contains(name) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
        if hashes.isEmpty {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: - Launchers in Applications

    // Made in a folder of its own beside the machines' folders and moved into place once signed, so that a launcher
    // is never seen half written. A bundle of another machine or not a launcher at its place is left alone.
    public func write(_ launcher: LauncherBundle) throws -> String {
        guard let folder = folderURL(launcher.folder), let destination = bundleURL(launcher.file, in: launcher.folder)
        else { throw LauncherWriteError.outsideItsFolder }
        guard isFree(destination, for: launcher.machine) else { throw LauncherWriteError.taken(launcher.file) }
        let manager = FileManager.default
        let staging = root.appending(path: ".staging/\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let made = staging.appending(path: launcher.file + ".app", directoryHint: .isDirectory)
        try Self.copyWithoutAttributes(template, to: made)
        try writeInfo(of: launcher, in: made)
        let resources = made.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try manager.createDirectory(at: resources, withIntermediateDirectories: true)
        try LauncherIcon.writeICNS(
            guest: launcher.pixels, badge: badge, to: resources.appending(path: "AppIcon.icns"))
        try? manager.removeItem(at: made.appending(path: "Contents/_CodeSignature", directoryHint: .isDirectory))
        try sign(made, identifier: launcher.identifier)
        let hash = try Self.codeDirectoryHash(of: made)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard isFree(destination, for: launcher.machine) else { throw LauncherWriteError.taken(launcher.file) }
        if manager.fileExists(atPath: Self.plainPath(destination)) {
            // Nothing of the earlier copy, such as its attributes, carries over.
            _ = try manager.replaceItemAt(destination, withItemAt: made, options: .usingNewMetadataOnly)
        } else {
            try manager.moveItem(at: made, to: destination)
        }
        register(destination)
        return hash
    }

    // The template's files, modes and links written anew, without its extended attributes, so that no quarantine of
    // the download OSMates came in reaches a launcher, which is a file osmatesd made on this Mac. copyfile(3) and
    // FileManager's copy would put a quarantine on the copy of a quarantined file.
    static func copyWithoutAttributes(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let from = source.path(percentEncoded: false)
        let to = destination.path(percentEncoded: false)
        let attributes = try manager.attributesOfItem(atPath: from)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory:
            try manager.createDirectory(atPath: to, withIntermediateDirectories: false)
            for name in try manager.contentsOfDirectory(atPath: from) {
                try copyWithoutAttributes(source.appending(path: name), to: destination.appending(path: name))
            }
        case .typeSymbolicLink:
            try manager.createSymbolicLink(
                atPath: to, withDestinationPath: manager.destinationOfSymbolicLink(atPath: from))
            return
        case .typeRegular:
            try Data(contentsOf: source).write(to: destination)
        default:
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: from])
        }
        if let mode = attributes[.posixPermissions] {
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: to)
        }
    }

    // The template's keys with the app's names and the machine's, its identifier and build, and the icon that the
    // write puts in Resources, which takes the place of an asset catalog's.
    func writeInfo(of launcher: LauncherBundle, in app: URL) throws {
        let file = app.appending(path: "Contents/Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        let read = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: &format)
        guard var info = read as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
        info["CFBundleIdentifier"] = launcher.identifier
        let name = LauncherNaming.cleaned(launcher.app.name)
        info["CFBundleName"] = name
        info["CFBundleDisplayName"] = name
        info["CFBundleIconFile"] = "AppIcon"
        info.removeValue(forKey: "CFBundleIconName")
        info[WireKeys.machineInfoKey] = launcher.machine.description
        info[WireKeys.appInfoKey] = launcher.app.id
        info[WireKeys.buildInfoKey] = launcher.build
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: file, options: .atomic)
    }

    func sign(_ app: URL, identifier: String) throws {
        let process = Process()
        process.executableURL = codesign
        // The template's hardened runtime and Enhanced Security entitlements stay, which macOS takes from ad hoc code.
        process.arguments = [
            "--force", "--sign", "-", "--preserve-metadata=entitlements,flags", "--identifier", identifier,
            app.path(percentEncoded: false),
        ]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let said = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LauncherWriteError.notSigned(String(decoding: said, as: UTF8.self))
        }
    }

    public static func codeDirectoryHash(of app: URL) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw LauncherWriteError.noCodeDirectoryHash
        }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
            let info = information as? [String: Any], let unique = info[kSecCodeInfoUnique as String] as? Data
        else { throw LauncherWriteError.noCodeDirectoryHash }
        return unique.hexText
    }

    public func remove(file: String, folder: String, of machine: VirtualMachineID) {
        guard let bundle = bundleURL(file, in: folder), Self.machine(of: bundle) == machine.description else { return }
        try? FileManager.default.removeItem(at: bundle)
    }

    // Only bundles whose Info.plist names the machine: a folder of another machine of the same name keeps its own.
    public func removeLaunchers(of machine: VirtualMachineID, folder: String) {
        let manager = FileManager.default
        guard let url = folderURL(folder) else { return }
        let entries = (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "app" && Self.machine(of: entry) == machine.description {
            try? manager.removeItem(at: entry)
        }
        if (try? manager.contentsOfDirectory(atPath: url.path))?.allSatisfy({ $0.hasPrefix(".") }) == true {
            try? manager.removeItem(at: url)
        }
    }

    public func foreignFiles(in folder: String, of machine: VirtualMachineID) -> Set<String> {
        guard let url = folderURL(folder) else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []
        return Set(
            names.filter { name in
                name.lowercased().hasSuffix(".app")
                    && Self.machine(of: url.appending(path: name)) != machine.description
            }.map { String($0.dropLast(4)) })
    }

    public func folders() -> [String] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        return entries.filter { entry in
            !entry.lastPathComponent.hasPrefix(".")
                && (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }.map(\.lastPathComponent)
    }

    public func moveFolder(_ folder: String, to new: String) -> Bool {
        let manager = FileManager.default
        guard folder != new, let source = folderURL(folder), let destination = folderURL(new),
            manager.fileExists(atPath: source.path(percentEncoded: false))
        else { return false }
        do {
            if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
                // A volume that ignores case finds the folder itself under a name that differs only in case, so it
                // moves through a name of its own.
                guard Self.isSameItem(source, destination) else { return false }
                let passing = root.appending(path: ".moving-\(UUID().uuidString)", directoryHint: .isDirectory)
                try manager.moveItem(at: source, to: passing)
                do {
                    try manager.moveItem(at: passing, to: destination)
                } catch {
                    try? manager.moveItem(at: passing, to: source)
                    throw error
                }
            } else {
                try manager.moveItem(at: source, to: destination)
            }
        } catch {
            return false
        }
        let entries = (try? manager.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "app" {
            register(entry)
        }
        return true
    }

    static func isSameItem(_ first: URL, _ second: URL) -> Bool {
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let one = (try? first.resourceValues(forKeys: key))?.fileResourceIdentifier,
            let other = (try? second.resourceValues(forKeys: key))?.fileResourceIdentifier
        else { return false }
        return one.isEqual(other)
    }

    public func open(file: String, folder: String) async throws {
        guard let bundle = bundleURL(file, in: folder) else { throw LauncherWriteError.outsideItsFolder }
        try await openApplication(bundle)
    }
}

public enum LauncherWriteError: Error, Hashable, Sendable, CustomStringConvertible {
    case notSigned(String)
    case noCodeDirectoryHash
    case noIcon
    case taken(String)
    case outsideItsFolder

    public var description: String {
        switch self {
        case .notSigned(let said): "codesign did not sign the launcher: \(said)"
        case .noCodeDirectoryHash: "The launcher's signature has no code directory hash."
        case .noIcon: "The launcher's icon was not written."
        case .taken(let file): "\(file).app is not this machine's launcher, so it stays."
        case .outsideItsFolder: "The launcher's name leads out of its machine's folder."
        }
    }
}

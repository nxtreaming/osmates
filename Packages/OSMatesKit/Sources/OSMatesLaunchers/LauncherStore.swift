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

    func folderURL(_ name: String) -> URL {
        root.appending(path: name, directoryHint: .isDirectory)
    }

    func bundleURL(_ file: String, in folder: String) -> URL {
        folderURL(folder).appending(path: file + ".app", directoryHint: .isDirectory)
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
    // is never seen half written.
    public func write(_ launcher: LauncherBundle) throws -> String {
        let manager = FileManager.default
        let staging = root.appending(path: ".staging/\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let made = staging.appending(path: launcher.file + ".app", directoryHint: .isDirectory)
        try manager.copyItem(at: template, to: made)
        try writeInfo(of: launcher, in: made)
        let resources = made.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try manager.createDirectory(at: resources, withIntermediateDirectories: true)
        try LauncherIcon.writeICNS(
            guest: launcher.pixels, badge: badge, to: resources.appending(path: "AppIcon.icns"))
        try? manager.removeItem(at: made.appending(path: "Contents/_CodeSignature", directoryHint: .isDirectory))
        try sign(made, identifier: launcher.identifier)
        let hash = try Self.codeDirectoryHash(of: made)
        try manager.createDirectory(at: folderURL(launcher.folder), withIntermediateDirectories: true)
        let destination = bundleURL(launcher.file, in: launcher.folder)
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: made)
        } else {
            try manager.moveItem(at: made, to: destination)
        }
        register(destination)
        return hash
    }

    // The template's keys with the app's names and the machine's, its identifier and build, and the icon that the
    // write puts in Resources, which takes the place of an asset catalog's.
    func writeInfo(of launcher: LauncherBundle, in app: URL) throws {
        let file = app.appending(path: "Contents/Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        let read = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: &format)
        guard var info = read as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
        info["CFBundleIdentifier"] = launcher.identifier
        info["CFBundleName"] = launcher.app.name
        info["CFBundleDisplayName"] = launcher.app.name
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

    public func remove(file: String, folder: String) {
        try? FileManager.default.removeItem(at: bundleURL(file, in: folder))
    }

    // Only bundles whose Info.plist names the machine: a folder of another machine of the same name keeps its own.
    public func removeLaunchers(of machine: VirtualMachineID, folder: String) {
        let manager = FileManager.default
        let url = folderURL(folder)
        let entries = (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "app" {
            let info = (try? Data(contentsOf: entry.appending(path: "Contents/Info.plist"))).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            }
            guard let identifier = info?["CFBundleIdentifier"] as? String,
                identifier.hasPrefix(Self.identifierPrefix),
                info?[WireKeys.machineInfoKey] as? String == machine.description
            else { continue }
            try? manager.removeItem(at: entry)
        }
        if (try? manager.contentsOfDirectory(atPath: url.path))?.allSatisfy({ $0.hasPrefix(".") }) == true {
            try? manager.removeItem(at: url)
        }
    }

    public func moveFolder(_ folder: String, to new: String) -> Bool {
        let manager = FileManager.default
        let destination = folderURL(new)
        guard folder != new, manager.fileExists(atPath: folderURL(folder).path),
            !manager.fileExists(atPath: destination.path)
        else { return false }
        do {
            try manager.moveItem(at: folderURL(folder), to: destination)
        } catch {
            return false
        }
        let entries = (try? manager.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.pathExtension == "app" {
            register(entry)
        }
        return true
    }

    public func open(file: String, folder: String) async throws {
        try await openApplication(bundleURL(file, in: folder))
    }
}

public enum LauncherWriteError: Error, Hashable, Sendable, CustomStringConvertible {
    case notSigned(String)
    case noCodeDirectoryHash
    case noIcon

    public var description: String {
        switch self {
        case .notSigned(let said): "codesign did not sign the launcher: \(said)"
        case .noCodeDirectoryHash: "The launcher's signature has no code directory hash."
        case .noIcon: "The launcher's icon was not written."
        }
    }
}

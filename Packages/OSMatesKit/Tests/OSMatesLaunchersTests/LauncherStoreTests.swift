import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import OSMatesLaunchers
import OSMatesSeamlessWire
import Synchronization
import Testing

// The launchers LauncherStore writes in a folder of the test's own, from a stand-in template whose program is a copy of
// /usr/bin/true, signed ad hoc with codesign as osmatesd signs them; LaunchServices is left alone (ADR-0249 point 12).
@Suite(.serialized, .timeLimit(.minutes(2))) struct LauncherStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "LauncherStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let machine = VirtualMachineID(UUID(uuidString: "6F1C2B4E-0000-4000-8000-0000000000C3")!)
    let notepad = TestApp("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", shade: 0x40)
    let registered = Registered()

    final class Registered: Sendable {
        let urls = Mutex<[URL]>([])
    }

    var root: URL { folder.appending(path: "Applications/OSMates", directoryHint: .isDirectory) }

    func store(badge: CGImage? = nil) throws -> LauncherStore {
        let template = folder.appending(path: "Helpers/\(LauncherStore.templateName)", directoryHint: .isDirectory)
        let program = template.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: program, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: program.appending(path: "OSMates App").path) {
            try FileManager.default.copyItem(
                at: URL(filePath: "/usr/bin/true"), to: program.appending(path: "OSMates App"))
            let info: [String: Any] = [
                "CFBundleExecutable": "OSMates App", "CFBundleIdentifier": "com.osmates.OSMates.App",
                "CFBundleName": "OSMates App", "CFBundlePackageType": "APPL", "CFBundleIconName": "AppIcon",
                WireKeys.machineInfoKey: "", WireKeys.appInfoKey: "",
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: template.appending(path: "Contents/Info.plist"))
            try run("/usr/bin/codesign", ["--force", "--sign", "-", template.path(percentEncoded: false)])
        }
        let registered = registered
        return LauncherStore(
            root: root, template: template, badge: badge,
            register: { url in registered.urls.withLock { $0.append(url) } },
            openApplication: { _ in })
    }

    @discardableResult
    func run(_ program: String, _ arguments: [String]) throws -> (status: Int32, said: String) {
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, said)
    }

    func bundle(_ name: String = "Notepad", in folder: String = "win") -> LauncherBundle {
        LauncherBundle(
            machine: machine, app: GuestApp(id: notepad.app.id, name: name, icon: notepad.app.icon),
            identifier: LauncherNaming.bundleIdentifier(machine: machine, app: notepad.app.id), folder: folder,
            file: name, build: "b1", pixels: notepad.pixels)
    }

    func clean() {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func writesANamedSignedLauncherWithItsIcon() throws {
        defer { clean() }
        let store = try store()
        let hash = try store.write(bundle())
        let app = root.appending(path: "win/Notepad.app", directoryHint: .isDirectory)
        let info = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: app.appending(path: "Contents/Info.plist")), format: nil) as? [String: Any])
        #expect(info["CFBundleIdentifier"] as? String == bundle().identifier)
        #expect(info["CFBundleName"] as? String == "Notepad" && info["CFBundleDisplayName"] as? String == "Notepad")
        #expect(info[WireKeys.machineInfoKey] as? String == machine.description)
        #expect(info[WireKeys.appInfoKey] as? String == notepad.app.id)
        #expect(info[WireKeys.buildInfoKey] as? String == "b1")
        #expect(info["CFBundleIconFile"] as? String == "AppIcon" && info["CFBundleIconName"] == nil)
        #expect(hash.isASCIIHex(count: 40, allowingUppercase: false))
        #expect(try LauncherStore.codeDirectoryHash(of: app) == hash)
        let verified = try run("/usr/bin/codesign", ["--verify", "--strict", app.path(percentEncoded: false)])
        #expect(verified.status == 0, "\(verified.said)")
        let shown = try run("/usr/bin/codesign", ["-dv", app.path(percentEncoded: false)])
        #expect(shown.said.contains("Identifier=\(bundle().identifier)"))
        let icon = try #require(
            CGImageSourceCreateWithURL(app.appending(path: "Contents/Resources/AppIcon.icns") as CFURL, nil))
        #expect(CGImageSourceGetCount(icon) >= 4)
        #expect(registered.urls.withLock { $0.map(\.path) } == [app.path])
        let staging =
            (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: ".staging").path)) ?? []
        #expect(staging.isEmpty, "nothing stays half written")
    }

    @Test func writingAgainReplacesItInPlaceWithANewSignature() throws {
        defer { clean() }
        let store = try store()
        let first = try store.write(bundle())
        var renamed = bundle()
        renamed.app.name = "Notepad Classic"
        let second = try store.write(renamed)
        #expect(first != second)
        #expect(try LauncherStore.codeDirectoryHash(of: root.appending(path: "win/Notepad.app")) == second)
    }

    @Test func removesOnlyTheMachinesOwnLaunchersAndThenTheFolder() throws {
        defer { clean() }
        let store = try store()
        try store.write(bundle())
        var other = bundle("Paint")
        other.machine = VirtualMachineID()
        try store.write(other)
        store.removeLaunchers(of: machine, folder: "win")
        let left = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "win").path)
        #expect(left == ["Paint.app"])
        store.removeLaunchers(of: other.machine, folder: "win")
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "win").path))
    }

    @Test func movesTheFolderUnlessTheNewNameIsTaken() throws {
        defer { clean() }
        let store = try store()
        try store.write(bundle())
        try store.write(bundle(in: "taken"))
        #expect(store.moveFolder("win", to: "taken") == false)
        #expect(store.moveFolder("win", to: "work"))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "work/Notepad.app").path))
        #expect(registered.urls.withLock { $0.last }?.path.hasSuffix("/work/Notepad.app") == true)
    }

    @Test func keepsRecordsAndIconsInTheMachinesBundle() throws {
        defer { clean() }
        let store = try store()
        let machineBundle = folder.appending(path: "win.osmate", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: machineBundle, withIntermediateDirectories: true)
        let index = LauncherIndex(
            folder: "win",
            launchers: [
                LauncherRecord(
                    app: notepad.app.id, name: "Notepad", file: "Notepad", identifier: "id", codeDirectoryHash: "00",
                    build: "b1", icon: notepad.app.icon)
            ])
        try store.saveIndex(index, in: machineBundle)
        #expect(store.index(in: machineBundle) == index)
        try store.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machineBundle)
        #expect(store.icons(in: machineBundle) == [notepad.app.icon])
        #expect(store.icon(notepad.app.icon, in: machineBundle) == notepad.pixels)
        store.keepIcons([], in: machineBundle)
        #expect(store.icons(in: machineBundle).isEmpty)
        try store.saveIndex(nil, in: machineBundle)
        #expect(store.index(in: machineBundle) == nil)
        #expect(throws: (any Error).self) { try store.saveIcon(notepad.pixels, hash: "../escape", in: machineBundle) }
    }

    static let quarantine = "com.apple.quarantine"

    func hasQuarantine(_ url: URL) -> Bool {
        getxattr(url.path(percentEncoded: false), Self.quarantine, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    @Test func aLauncherCarriesNoneOfTheTemplatesAttributes() throws {
        defer { clean() }
        let store = try store()
        let marked = [
            store.template, store.template.appending(path: "Contents/Info.plist"),
            store.template.appending(path: "Contents/MacOS/OSMates App"),
        ]
        let value = Array("0081;675a1b2c;Safari;".utf8)
        for url in marked {
            let status = setxattr(url.path(percentEncoded: false), Self.quarantine, value, value.count, 0, 0)
            #expect(status == 0)
            #expect(hasQuarantine(url))
        }
        try store.write(bundle())
        let app = root.appending(path: "win/Notepad.app", directoryHint: .isDirectory)
        let inside = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        let items = [app] + inside.compactMap { $0 as? URL }
        #expect(items.count > 3)
        #expect(items.filter(hasQuarantine).isEmpty)
        let program = app.appending(path: "Contents/MacOS/OSMates App")
        #expect(FileManager.default.isExecutableFile(atPath: program.path(percentEncoded: false)), "modes stay")
        let verified = try run("/usr/bin/codesign", ["--verify", "--strict", app.path(percentEncoded: false)])
        #expect(verified.status == 0, "\(verified.said)")
    }

    @Test func namesTheAppWithItsCleanedName() throws {
        defer { clean() }
        let store = try store()
        var launcher = bundle("ACDC Live")
        launcher.app.name = "AC/DC:\u{202E} Live\n"
        try store.write(launcher)
        let plist = root.appending(path: "win/ACDC Live.app/Contents/Info.plist")
        let info = try #require(
            PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        #expect(info["CFBundleName"] as? String == "ACDC Live")
        #expect(info["CFBundleDisplayName"] as? String == "ACDC Live")
    }

    // A bundle of the same name that names another machine, or no launcher at all.
    func others(_ store: LauncherStore) throws -> VirtualMachineID {
        var paint = bundle("Paint")
        paint.machine = VirtualMachineID()
        try store.write(paint)
        let tool = root.appending(path: "win/Tool.app/Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tool, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.Tool", WireKeys.machineInfoKey: machine.description],
            format: .xml, options: 0
        ).write(to: tool.appending(path: "Info.plist"))
        return paint.machine
    }

    @Test func neverWritesOverOrRemovesABundleThatIsNotTheMachines() throws {
        defer { clean() }
        let store = try store()
        let other = try others(store)
        #expect(store.foreignFiles(in: "win", of: machine) == ["Paint", "Tool"])
        for file in ["Paint", "Tool"] {
            #expect(throws: LauncherWriteError.taken(file)) { try store.write(bundle(file)) }
            store.remove(file: file, folder: "win", of: machine)
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "win/\(file).app").path))
        }
        let paint = root.appending(path: "win/Paint.app/Contents/Info.plist")
        let info = try #require(
            PropertyListSerialization.propertyList(from: Data(contentsOf: paint), format: nil) as? [String: Any])
        #expect(info[WireKeys.machineInfoKey] as? String == other.description)
        store.remove(file: "Paint", folder: "win", of: other)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "win/Paint.app").path))
    }

    @Test func refusesNamesThatLeadOutOfTheMachinesFolder() async throws {
        defer { clean() }
        let store = try store()
        try store.write(bundle())
        for (file, folder) in [("Notepad", "../Helpers"), ("../Notepad", "win"), ("Notepad", ".."), ("x", "a/b")] {
            #expect(throws: LauncherWriteError.outsideItsFolder) { try store.write(bundle(file, in: folder)) }
            await #expect(throws: LauncherWriteError.outsideItsFolder) {
                try await store.open(file: file, folder: folder)
            }
        }
        store.remove(file: "../win/Notepad", folder: "win", of: machine)
        store.removeLaunchers(of: machine, folder: "../OSMates/win")
        #expect(store.moveFolder("win", to: "../Elsewhere") == false)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "win/Notepad.app").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Applications/Elsewhere").path))
        let link = root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "win"))
        store.removeLaunchers(of: machine, folder: "linked")
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "win/Notepad.app").path))
    }

    @Test func movesAFolderWhoseNameChangesOnlyInCase() throws {
        defer { clean() }
        let store = try store()
        try store.write(bundle())
        #expect(store.moveFolder("win", to: "Win"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") } == ["Win"])
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Win/Notepad.app").path))
        #expect(store.folders() == ["Win"])
    }

    @Test func theBadgeTakesTheLowerTrailingThird() throws {
        let red = TestApp("red", name: "Red", shade: 0)
        var pixels = red.pixels
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            pixels[offset + 2] = 0xff
            pixels[offset + 3] = 0xff
        }
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let blue = try #require(
            CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        blue.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        blue.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let file = FileManager.default.temporaryDirectory.appending(path: "badge-\(UUID().uuidString).icns")
        defer { try? FileManager.default.removeItem(at: file) }
        try LauncherIcon.writeICNS(guest: pixels, badge: try #require(blue.makeImage()), to: file)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let largest = try #require(
            (0..<CGImageSourceGetCount(source)).compactMap { CGImageSourceCreateImageAtIndex(source, $0, nil) }
                .max { $0.width < $1.width })
        let side = largest.width
        let context = try #require(
            CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(largest, in: CGRect(x: 0, y: 0, width: side, height: side))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // Rows top first in memory: the bottom right pixel is blue, the top left red.
        let bottomRight = ((side - 2) * side + side - 2) * 4
        #expect(bytes[bottomRight + 2] > 200 && bytes[bottomRight] < 50)
        #expect(bytes[0] > 200 && bytes[2] < 50)
    }
}

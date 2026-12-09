import Foundation
import OSMatesDomain
import OSMatesProcess
import OSMatesTesting
import Testing

@testable import OSMatesStorage

// The media's volume mounts on a folder only its user can enter, made before the attach, as diskutil on macOS 26 needs,
// and removed once nothing is mounted on it. Only diskutil's word that the file has no volume makes it the wrong file;
// a mount point it cannot use is its own failure, with its command, status and words (ADR-0104, ADR-0244).
@Suite(.serialized, .timeLimit(.minutes(1))) final class MountedImageTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-mounted-image-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func mountsOnAPrivateFolderMadeBeforeTheAttachAndRemovedAfterTheEject() async throws {
        let volume = root.appending(path: "volume", directoryHint: .isDirectory)
        let sources = volume.appending(path: "sources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try Data("Windows PE".utf8).write(to: sources.appending(path: "boot.wim"))
        let copy = root.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let stub = try diskutil(
            attach: """
                cat <<'PLIST'
                <?xml version="1.0" encoding="UTF-8"?>
                <plist version="1.0"><dict><key>system-entities</key><array>
                <dict><key>dev-entry</key><string>/dev/disk99</string></dict>
                <dict><key>dev-entry</key><string>/dev/disk99s1</string>
                <key>mount-point</key><string>\(volume.path)</string></dict>
                </array></dict></plist>
                PLIST
                """)

        try await MountedImage.copy(["sources/boot.wim"], from: iso, to: copy, diskutil: stub.path)

        #expect(try note("at-attach") == "Directory 700")
        #expect(try note("at-eject") == "Directory 700")
        #expect(try note("ejected") == "/dev/disk99")
        #expect(!FileManager.default.fileExists(atPath: try note("point")))
        #expect(try Data(contentsOf: copy.appending(path: "sources/boot.wim")) == Data("Windows PE".utf8))
    }

    // The beta's "it has no UDF volume" for a Windows ISO that was fine (#417).
    @Test func aMountPointDiskutilRefusesIsItsFailureNotTheFiles() async throws {
        let stub = try diskutil(
            attach: """
                echo "Error: Mount point $(cat "$notes/point") doesn't exist" >&2
                exit 1
                """)

        let failure = await #expect(throws: ToolFailure.self) {
            try await MountedImage.copy(["sources/boot.wim"], from: self.iso, to: self.root, diskutil: stub.path)
        }

        let point = try note("point")
        #expect(
            failure
                == ToolFailure(
                    command:
                        "\(stub.path) image attach --plist --readOnly --nobrowse --mountPoint \(point) \(iso.path)",
                    end: .exited(1), said: "Error: Mount point \(point) doesn't exist"))
        #expect(!FileManager.default.fileExists(atPath: point))
    }

    @Test func anAttachThatPrintsNoPropertyListIsDiskutilsFailureNotTheFiles() async throws {
        let stub = try diskutil(attach: "echo 'Volume mounted'")

        let error = await #expect(throws: DiscImageError.self) {
            try await MountedImage.copy(["sources/boot.wim"], from: self.iso, to: self.root, diskutil: stub.path)
        }

        #expect(error?.reason.hasPrefix("\(stub.path) image attach --plist ") == true)
        #expect(error?.reason.hasSuffix("printed no property list") == true)
        #expect(try note("ejected") == note("point"), "what may have mounted on the point is ejected")
    }

    // The copy is made, so an eject diskutil refuses is said where it is noted and fails nothing.
    @Test func anEjectThatFailsIsNotedAndLeavesTheCopy() async throws {
        let volume = root.appending(path: "volume", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: volume.appending(path: "sources"), withIntermediateDirectories: true)
        try Data("Windows PE".utf8).write(to: volume.appending(path: "sources/boot.wim"))
        let copy = root.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        let stub = try diskutil(
            attach: """
                cat <<'PLIST'
                <?xml version="1.0" encoding="UTF-8"?>
                <plist version="1.0"><dict><key>system-entities</key><array>
                <dict><key>dev-entry</key><string>/dev/disk99</string>
                <key>mount-point</key><string>\(volume.path)</string></dict>
                </array></dict></plist>
                PLIST
                """, eject: "echo 'Error: Resource busy' >&2; exit 16")
        var noted: [ToolFailure] = []

        try await MountedImage.copy(
            ["sources/boot.wim"], from: iso, to: copy, diskutil: stub.path, ejectFailed: { noted.append($0) })

        #expect(
            noted
                == [
                    ToolFailure(
                        command: "\(stub.path) eject /dev/disk99", end: .exited(16), said: "Error: Resource busy")
                ])
        #expect(try Data(contentsOf: copy.appending(path: "sources/boot.wim")) == Data("Windows PE".utf8))
    }

    @Test func aFileMacOSMountsNoVolumeFromIsNotUDF() async throws {
        try Data((0..<(1 << 20)).map { _ in UInt8.random(in: 0...255) }).write(to: iso)

        await #expect(throws: WindowsMediaProblem.notUDF) {
            try await MountedImage.copy(["sources/boot.wim"], from: self.iso, to: self.root)
        }
    }

    // #417 itself on macOS 26, whose diskutil refuses a mount point that doesn't exist; CI's macOS 26 job runs it.
    @Test func copiesFromTheVolumeMacOSMountsAndDetachesIt() async throws {
        let iso = try await HybridImage.make(["sources/boot.wim": Data("Windows PE".utf8)], format: ["-udf"])
        let copy = root.appending(path: "copy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)

        try await MountedImage.copy(["sources/boot.wim"], from: iso, to: copy)

        #expect(try Data(contentsOf: copy.appending(path: "sources/boot.wim")) == Data("Windows PE".utf8))
        let info = try await Tool.run("/usr/bin/hdiutil", ["info", "-plist"])
        let images = (try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any])?["images"]
        let paths = (images as? [[String: Any]] ?? []).compactMap { $0["image-path"] as? String }
        #expect(!paths.contains(iso.path), "\(paths)")
    }

    @Test func keepsAMountPointUntilNothingIsMountedOnIt() async throws {
        let image = root.appending(path: "small.dmg")
        _ = try await Tool.run(
            "/usr/bin/hdiutil",
            ["create", "-quiet", "-size", "1m", "-fs", "HFS+", "-volname", "OSMatesMount", image.path])
        let point = try PrivateMountPoint(in: root)
        let attributes = try FileManager.default.attributesOfItem(atPath: point.url.path)
        #expect(attributes[.type] as? FileAttributeType == .typeDirectory)
        #expect(attributes[.posixPermissions] as? Int == 0o700)

        _ = try await Tool.run(
            MountedImage.diskutil, ["image", "attach", "--nobrowse", "--mountPoint", point.url.path, image.path])
        #expect(throws: POSIXError(.EBUSY)) { try point.remove() }
        #expect(FileManager.default.fileExists(atPath: point.url.path))
        _ = try await Tool.run(MountedImage.diskutil, ["eject", point.url.path])

        try point.remove()
        #expect(!FileManager.default.fileExists(atPath: point.url.path))
    }

    @Test func keepsAMountPointThatHoldsAnything() throws {
        let point = try PrivateMountPoint(in: root)
        let left = point.url.appending(path: "left")
        try Data().write(to: left)

        #expect(throws: POSIXError(.ENOTEMPTY)) { try point.remove() }
        #expect(FileManager.default.fileExists(atPath: left.path))
    }

    var iso: URL { root.appending(path: "Win11_Arm64.iso") }

    // A diskutil that notes the mount point an attach names and what is there, as it does at the eject, then runs
    // `attach` or `eject`, whose scripts read the notes' folder as $notes.
    func diskutil(attach: String, eject: String = "exit 0") throws -> URL {
        let stub = root.appending(path: "diskutil")
        let script = """
            #!/bin/sh
            notes='\(root.path)'
            if [ "$1" = eject ]; then
                echo "$2" > "$notes/ejected"
                stat -f '%HT %Lp' "$(cat "$notes/point")" > "$notes/at-eject"
                \(eject)
            fi
            while [ $# -gt 1 ]; do
                [ "$1" = --mountPoint ] && echo "$2" > "$notes/point"
                shift
            done
            stat -f '%HT %Lp' "$(cat "$notes/point")" > "$notes/at-attach"
            \(attach)

            """
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return stub
    }

    func note(_ name: String) throws -> String {
        try String(contentsOf: root.appending(path: name), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

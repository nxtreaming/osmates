import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// ADR-0249 point 12: a launcher's identifier carries no guest text, and its file name is the app's, cleaned.
@Suite struct LauncherNamingTests {
    static let machine = VirtualMachineID(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!)
    static let notepad = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"

    @Test func namesTheBundleByAHashOfTheMachineAndTheApp() {
        let identifier = LauncherNaming.bundleIdentifier(machine: Self.machine, app: Self.notepad)
        let digest = SHA256.hash(data: Data("6F9619FF-8B86-D011-B42D-00C04FC964FF\u{0}\(Self.notepad)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        #expect(identifier == "com.osmates.OSMates.App." + hex.prefix(32))
        #expect(identifier == LauncherNaming.bundleIdentifier(machine: Self.machine, app: Self.notepad), "stable")
        #expect(!identifier.contains("Notepad"))
    }

    @Test func tellsMachinesAndAppsApart() {
        let other = VirtualMachineID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let identifiers: Set = [
            LauncherNaming.bundleIdentifier(machine: Self.machine, app: Self.notepad),
            LauncherNaming.bundleIdentifier(machine: other, app: Self.notepad),
            LauncherNaming.bundleIdentifier(
                machine: Self.machine, app: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App"),
        ]
        #expect(identifiers.count == 3)
    }

    @Test(arguments: [
        ("Notepad", "Notepad"),
        ("  Paint 3D  ", "Paint 3D"),
        ("AC/DC: Live", "ACDC Live"),
        (".hidden", "hidden"),
        ("..  .config", "config"),
        ("Tab\there\u{7}", "Tabhere"),
        ("Bell\u{202E}txt.exe", "Belltxt.exe"),
        ("Café 🎨", "Café 🎨"),
        ("Wait... what", "Wait. what"),
        ("", "App"),
        ("/:\u{0}.", "App"),
    ])
    func cleansTheAppsName(name: String, file: String) {
        #expect(LauncherNaming.fileName(appName: name, taken: []) == file)
    }

    @Test func cutsTheNameToSixtyFourCharacters() {
        let long = String(repeating: "é", count: 70)
        #expect(LauncherNaming.fileName(appName: long, taken: []) == String(repeating: "é", count: 64))
        let spaced = String(repeating: "a", count: 63) + " b"
        #expect(LauncherNaming.fileName(appName: spaced, taken: []) == String(repeating: "a", count: 63))
        let wide = String(repeating: "👩‍👩‍👧‍👦", count: 64)
        #expect(LauncherNaming.fileName(appName: wide, taken: []).utf8.count <= LauncherNaming.maximumBytes)
    }

    @Test func numbersAppsThatShareANameWithoutCase() {
        #expect(LauncherNaming.fileName(appName: "Notepad", taken: ["notepad"]) == "Notepad 2")
        #expect(LauncherNaming.fileName(appName: "Notepad", taken: ["NOTEPAD", "Notepad 2"]) == "Notepad 3")
        #expect(LauncherNaming.fileName(appName: "Notepad", taken: ["Notepad 2"]) == "Notepad")
        #expect(LauncherNaming.fileName(appName: "", taken: ["app"]) == "App 2")
        #expect(LauncherNaming.fileName(appName: "Cafe\u{301}", taken: ["café"]) == "Café 2")
        let long = String(repeating: "a", count: 64)
        let numbered = LauncherNaming.fileName(appName: long, taken: [long])
        #expect(numbered == String(repeating: "a", count: 62) + " 2")
    }

    @Test func namesTheMachinesFolderAlike() {
        #expect(LauncherNaming.folderName(machineName: "Windows 11: Work/Home") == "Windows 11 WorkHome")
        #expect(LauncherNaming.folderName(machineName: ".") == "App")
        #expect(LauncherNaming.folderName(machineName: "Win", taken: ["win"]) == "Win 2")
        #expect(LauncherNaming.folderName(machineName: "Win", taken: ["Work"]) == "Win")
    }

    @Test func knowsAMachinesFolderAndItsNumberedForms() {
        #expect(LauncherNaming.isFolder("Win: 11", ofMachineNamed: "Win: 11") == false)
        #expect(LauncherNaming.isFolder("Win 11", ofMachineNamed: "Win: 11"))
        #expect(LauncherNaming.isFolder("Win 11 2", ofMachineNamed: "Win: 11"))
        #expect(LauncherNaming.isFolder("Win 11 17", ofMachineNamed: "Win 11"))
        #expect(LauncherNaming.isFolder("Win 11 1", ofMachineNamed: "Win 11") == false)
        #expect(LauncherNaming.isFolder("Win 11 02", ofMachineNamed: "Win 11") == false)
        #expect(LauncherNaming.isFolder("win 11", ofMachineNamed: "Win 11") == false, "a change of case moves it")
        #expect(LauncherNaming.isFolder("Win 1", ofMachineNamed: "Win 11") == false)
        let long = String(repeating: "a", count: 64)
        #expect(LauncherNaming.isFolder(String(repeating: "a", count: 62) + " 2", ofMachineNamed: long))
    }

    @Test(arguments: [
        ("Notepad", true), ("Notepad 2", true), ("Wait. what", true), ("../Applications", false),
        ("a..b", false), (".hidden", false), ("AC/DC", false), (" Paint", false), ("Bell\u{202E}", false),
        ("", false), (String(repeating: "a", count: 65), false),
    ])
    func takesOnlyNamesItWouldHaveMade(name: String, clean: Bool) {
        #expect(LauncherNaming.isClean(name) == clean)
    }
}

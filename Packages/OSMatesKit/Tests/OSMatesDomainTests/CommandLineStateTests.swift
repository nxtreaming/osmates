import Foundation
import OSMatesDomain
import Testing

// Where osmates is on an account, and what keeps this copy from linking it (ADR-0127 point 3).
struct CommandLineStateTests {
    let thisApp = "/Applications/OSMates.app"
    let command = "/Applications/OSMates.app/Contents/Helpers/osmates"

    func state(
        _ scan: CommandLineScan, readOnly: Bool = false, elsewhere: ServiceIdentity? = nil
    ) -> CommandLineState {
        CommandLineState.of(scan, thisApp: thisApp, pathLines: .off, readOnly: readOnly, serviceElsewhere: elsewhere)
    }

    @Test func thisAppWhenThePersonalLinkReachesIt() {
        #expect(state(CommandLineScan(personal: .link(to: command))).personal == .thisApp)
        #expect(state(CommandLineScan(personal: .link(to: command + "/"))).personal == .thisApp)
        #expect(state(CommandLineScan(personal: .nothing)).personal == .none)
    }

    @Test func homebrewNeedsItsCaskroom() {
        let link = CommandLineLink(
            path: "/opt/homebrew/bin/osmates",
            target: "/Applications/OSMates.app/Contents/Helpers/osmates")
        #expect(state(CommandLineScan(personal: .nothing, homebrew: link, hasCaskroom: true)).homebrew == link)
        #expect(state(CommandLineScan(personal: .nothing, homebrew: link, hasCaskroom: false)).homebrew == nil)
        let other = CommandLineLink(path: link.path, target: "/opt/homebrew/Cellar/osmates/1/bin/x")
        #expect(state(CommandLineScan(personal: .nothing, homebrew: other, hasCaskroom: true)).homebrew == nil)
    }

    @Test func byHandInUsrLocalBin() {
        let link = CommandLineLink(path: "/usr/local/bin/osmates", target: command)
        #expect(state(CommandLineScan(personal: .nothing, byHand: link)).byHand == link)
        let other = CommandLineLink(path: link.path, target: "/usr/local/Cellar/osmates")
        #expect(state(CommandLineScan(personal: .nothing, byHand: other)).byHand == nil)
    }

    @Test func anotherCopyNamesItsAppAndVersion() {
        let scan = CommandLineScan(
            personal: .link(to: "/Users/dat/Downloads/OSMates.app/Contents/Helpers/osmates"),
            personalBuild: AppBuild(version: "0.3.0", signature: "aa"))
        #expect(state(scan).personal == .anotherCopy(app: "/Users/dat/Downloads/OSMates.app", version: "0.3.0"))
    }

    @Test func aGoneCopyHasNoVersion() {
        let scan = CommandLineScan(personal: .link(to: "/Volumes/Old/OSMates.app/Contents/Helpers/osmates"))
        #expect(state(scan).personal == .anotherCopy(app: "/Volumes/Old/OSMates.app", version: nil))
    }

    @Test func notOursForAFileOrALinkToAnotherProgram() {
        #expect(state(CommandLineScan(personal: .other)).personal == .notOurs)
        #expect(state(CommandLineScan(personal: .link(to: "/usr/local/bin/other"))).personal == .notOurs)
        #expect(
            state(CommandLineScan(personal: .link(to: "/Applications/OSMates.app/Contents/MacOS/OSMates"))).personal
                == .notOurs)
    }

    @Test func readOnlyBlocksLinking() {
        #expect(state(CommandLineScan(personal: .nothing), readOnly: true).blocked == .readOnly)
        #expect(state(CommandLineScan(personal: .nothing)).blocked == nil)
    }

    @Test func serviceElsewhereBlocksLinking() {
        let identity = ServiceIdentity(
            build: AppBuild(version: "0.4.0", signature: "bb"), application: "/Applications/OSMates.app",
            processIdentifier: 512, phase: .serving)
        let blocked = state(CommandLineScan(personal: .nothing), elsewhere: identity).blocked
        #expect(blocked == .serviceElsewhere(identity))
        #expect(state(CommandLineScan(personal: .nothing), readOnly: true, elsewhere: identity).blocked == .readOnly)
    }

    @Test func aCommandOfAnAppEndsInHelpersOsmates() {
        #expect(CommandLineLink.isOSMatesCommand(command))
        #expect(CommandLineLink.app(ofCommand: command) == thisApp)
        #expect(CommandLineLink.isOSMatesCommand("/Users/dat/Applications/OSMates 2.app/Contents/Helpers/osmates"))
        #expect(!CommandLineLink.isOSMatesCommand("/x/osmates"))
        #expect(!CommandLineLink.isOSMatesCommand("/Applications/OSMates.app/Contents/MacOS/OSMates"))
        #expect(!CommandLineLink.isOSMatesCommand("/.app/Contents/Helpers/osmates"))
        #expect(!CommandLineLink.isOSMatesCommand("OSMates.app/Contents/Helpers/osmates"))
    }
}

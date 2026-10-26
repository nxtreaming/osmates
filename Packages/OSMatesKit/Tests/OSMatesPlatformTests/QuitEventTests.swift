import CoreServices
import Foundation
import OSMatesPlatform
import Testing

// macOS's quit carries a reason or comes from loginwindow; the Dock's and another process's do not (ADR-0091).
@Suite struct QuitEventTests {
    static func quit(_ class: AEEventClass = kCoreEventClass, _ id: AEEventID = kAEQuitApplication)
        -> NSAppleEventDescriptor
    {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: `class`, eventID: id, targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
    }

    static func event(_ event: NSAppleEventDescriptor, from sender: String? = nil) -> QuitEvent {
        QuitEvent(event, senderIdentifier: { _ in sender })
    }

    @Test func readsTheReasonAsAnAttribute() {
        let logout = Self.quit()
        logout.setAttribute(NSAppleEventDescriptor(enumCode: kAEReallyLogOut), forKeyword: kAEQuitReason)
        let restart = Self.quit()
        restart.setAttribute(NSAppleEventDescriptor(typeCode: kAERestart), forKeyword: kAEQuitReason)

        #expect(Self.event(logout).isMacOS && Self.event(logout).reason == kAEReallyLogOut)
        #expect(Self.event(restart).isMacOS && Self.event(restart).reason == kAERestart)
        #expect(Self.event(logout).description == "reason rlgo, sender a process without a bundle identifier")
    }

    @Test func readsTheReasonAsAParameter() {
        let logout = Self.quit()
        logout.setParam(NSAppleEventDescriptor(enumCode: kAEReallyLogOut), forKeyword: kAEQuitReason)
        let restart = Self.quit()
        restart.setParam(NSAppleEventDescriptor(typeCode: kAERestart), forKeyword: kAEQuitReason)

        #expect(Self.event(logout).isMacOS && Self.event(logout).reason == kAEReallyLogOut)
        #expect(Self.event(restart).isMacOS && Self.event(restart).reason == kAERestart)
    }

    @Test(arguments: [kAEShutDown, kAEQuitAll, 0x7A7A_7A7A])
    func anyReasonIsMacOSs(code: FourCharCode) {
        let quit = Self.quit()
        quit.setAttribute(NSAppleEventDescriptor(enumCode: code), forKeyword: kAEQuitReason)

        #expect(Self.event(quit).isMacOS && Self.event(quit).reason == code)
    }

    @Test func aQuitFromLoginWindowIsMacOSs() {
        let event = Self.event(Self.quit(), from: "com.apple.loginwindow")

        #expect(event.isMacOS && event.reason == nil && event.sender == .loginWindow)
    }

    @Test func theDocksQuitIsThePersonsAndActivates() {
        let event = Self.event(Self.quit(), from: "com.apple.dock")

        #expect(!event.isMacOS && event.activates)
    }

    @Test(arguments: ["com.apple.dt.xctest.tool", nil])
    func anotherProcesssQuitNeitherIsMacOSsNorActivates(sender: String?) {
        let event = Self.event(Self.quit(), from: sender)

        #expect(!event.isMacOS && !event.activates && event.sender == .other(sender))
    }

    @Test func onlyAQuitEventReadsAReason() {
        let open = Self.quit(kCoreEventClass, kAEOpenDocuments)
        open.setParam(NSAppleEventDescriptor(enumCode: kAEReallyLogOut), forKeyword: kAEQuitReason)

        #expect(!Self.event(open).isMacOS && Self.event(open).reason == nil)
    }
}

import Foundation
import Testing

@testable import OSMatesDomain

// Only whole lines of the set-up, whatever else the guest writes on its console (ADR-0136).
struct DesktopSetUpReportTests {
    @Test func progressLinesInOrderTheLastWins() {
        let tail =
            "[   12.000] kernel line\r\nOSMATES-DESKTOP progress 0\r\nOSMATES-DESKTOP progress 7\r\n"
            + "Unpacking xfce4 ...\r\nOSMATES-DESKTOP progress 42\r\n"
        #expect(DesktopSetUpReport.read(tail) == DesktopSetUpReport(progress: 42))
    }

    @Test func aProgressPastTheEndIsClamped() {
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP progress 250\n").progress == 100)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP progress 1000\n").progress == nil, "four digits")
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP progress -1\n").progress == nil)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP progress \n").progress == nil)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP progress 5x\n").progress == nil)
    }

    @Test func otherLinesAreIgnored() {
        let tail =
            "xprogress 5\nOSMATES-DESKTOP xprogress 5\n OSMATES-DESKTOP progress 9\nOSMATES-DESKTOPprogress 9\n"
            + "osmates-desktop installed\nOSMATES-DESKTOP installed now\n[ 1.0] OSMATES-DESKTOP installed\n"
        #expect(DesktopSetUpReport.read(tail) == DesktopSetUpReport())
    }

    @Test func installed() {
        let tail = "OSMATES-DESKTOP progress 99\nOSMATES-DESKTOP installed\r\n[  260.1] reboot: Power down\r\n"
        #expect(DesktopSetUpReport.read(tail) == DesktopSetUpReport(progress: 99, installed: true))
    }

    // The set-up writes a newline before each line: the getty's prompt and systemd's terminal resets leave the line
    // open, as on probe 1's console.
    @Test func aLineAfterAnOpenLineIsRead() {
        let reset = "\u{1B}[!p\u{1B}]104\u{07}\u{1B}[?7h\u{1B}[6n\u{1B}[32766;32766H\u{1B}[6n"
        let failed = "\(reset)\r\nOSMATES-DESKTOP failed update: exit 100\r\n"
        #expect(DesktopSetUpReport.read(failed) == DesktopSetUpReport(failure: "update: exit 100"))
        let installed = "\r\r\nDebian GNU/Linux 13 lx03-p1 hvc0\r\n\r\nlx03-p1 login: \r\nOSMATES-DESKTOP installed\r\n"
        #expect(DesktopSetUpReport.read(installed) == DesktopSetUpReport(installed: true))
        #expect(DesktopSetUpReport.read("lx03-p1 login: OSMATES-DESKTOP installed\r\n") == DesktopSetUpReport())
    }

    @Test func aFailureIsCutAndControlCharactersAreRefused() {
        #expect(
            DesktopSetUpReport.read("OSMATES-DESKTOP failed install: exit 100\n").failure == "install: exit 100")
        let long = String(repeating: "x", count: 300)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP failed \(long)\n").failure?.count == 200)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP failed bad\u{1B}[31m\n").failure == nil)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP failed caf\u{E9}\n").failure == nil)
        #expect(DesktopSetUpReport.read("OSMATES-DESKTOP failed\n").failure == "")
        let both = "OSMATES-DESKTOP failed update: exit 1\nOSMATES-DESKTOP failed install: exit 2\n"
        #expect(DesktopSetUpReport.read(both).failure == "install: exit 2")
    }

    @Test func anEmptyTail() {
        #expect(DesktopSetUpReport.read("") == DesktopSetUpReport())
        #expect(DesktopSetUpReport.read("\n\r\n") == DesktopSetUpReport())
    }
}

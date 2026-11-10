import Foundation
import Testing

@testable import OSMatesDomain

// What the Windows agent says of BitLocker is a code or a count in Microsoft's range, or it is refused (ADR-0172).
@Suite struct GuestBitLockerTests {
    static let encrypted = BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: true)

    @Test func acceptsWhatWindowsGives() {
        #expect(Self.encrypted.violation == nil)
        #expect(BitLockerStatus.absent.violation == nil)
        for conversion in BitLockerStatus.conversions {
            var status = Self.encrypted
            status.conversion = conversion
            #expect(status.violation == nil)
        }
        var suspended = Self.encrypted
        suspended.suspendCount = 15
        #expect(suspended.violation == nil)
    }

    @Test func refusesWhatWindowsNeverGives() {
        let wrong: [BitLockerStatus] = [
            BitLockerStatus(present: true, conversion: 6, protection: 1, tpmProtector: true),
            BitLockerStatus(present: true, conversion: -1, protection: 1, tpmProtector: true),
            BitLockerStatus(present: true, conversion: 1, protection: 3, tpmProtector: true),
            BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: true, suspendCount: 16),
            BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: true, suspendCount: -1),
            BitLockerStatus(present: true, protection: 1, tpmProtector: true),
            BitLockerStatus(present: true, conversion: 1, protection: 1),
        ]
        for status in wrong {
            #expect(status.violation != nil, "\(status)")
        }
    }

    // A suspension ended by a resume, with a protector the TPM unseals.
    @Test func protectedByTheTPMOnlyWithoutASuspension() {
        #expect(Self.encrypted.isProtectedByTPM)
        var suspended = Self.encrypted
        suspended.suspendCount = 0
        #expect(!suspended.isProtectedByTPM)
        var password = Self.encrypted
        password.tpmProtector = false
        #expect(!password.isProtectedByTPM)
        #expect(!BitLockerStatus.absent.isProtectedByTPM)
    }

    @Test func readsBitLockerOnItsOwnScreenInAnyLanguage() {
        let shown: [[String]] = [
            ["BitLocker recovery", "Enter the recovery key for this drive"],
            ["BitLocker-Wiederherstellung", "Geben Sie den Wiederherstellungsschlüssel ein"],
            ["Enter the PIN to unlock this drive", "Press the Insert key to see the PIN", "BitLocker"],
        ]
        for lines in shown {
            #expect(
                WindowsScreen.showsBitLocker(
                    in: lines.map { ScreenText(text: $0, confidence: 1, x: 0, y: 0, width: 100, height: 10) }),
                "\(lines)")
        }
        let login = ["Ana", "PIN", "Sign-in options"].map {
            ScreenText(text: $0, confidence: 1, x: 0, y: 0, width: 100, height: 10)
        }
        #expect(!WindowsScreen.showsBitLocker(in: login))
    }
}

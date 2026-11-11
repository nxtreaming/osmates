import Foundation
import Testing

@testable import OSMatesDomain

// What Windows PowerShell under -EncodedCommand writes to standard error, as a person reads it.
@Suite struct PowerShellStandardErrorTests {
    static let objs = #"<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">"#
    // As Windows 11 wrote it in an agent sandbox, the reason between the CLIXML line and the progress record.
    static let progress =
        objs + #"<Obj S="progress" RefId="0"><TN RefId="0"><T>System.Management.Automation.PSCustomObject</T>"#
        + #"<T>System.Object</T></TN><MS><I64 N="SourceId">1</I64><PR N="Record"><AV>Preparing modules for first "#
        + #"use.</AV><AI>0</AI><Nil /><PI>-1</PI><PC>-1</PC><T>Completed</T><SR>-1</SR><SD> </SD></PR></MS></Obj>"#
        + "</Objs>"

    func text(_ standardError: String) -> String {
        PowerShellStandardError.text(of: Data(standardError.utf8))
    }

    @Test func dropsTheCLIXMLLineAndTheProgressRecords() {
        let limit = "the machine inactivity limit locks Windows after 300 s until it next starts"
        #expect(text("#< CLIXML\r\n" + limit + Self.progress) == limit)
        #expect(text("#< CLIXML\n" + Self.progress + limit) == limit)
        #expect(text("#< CLIXML\r\n" + Self.progress) == "")
    }

    // Each line of an error record is a string of its own, CR LF and all.
    @Test func keepsTheErrorLinesDecoded() {
        let error =
            "#< CLIXML\r\n" + Self.objs + #"<S S="Error">Add-Content : Access to the path &apos;C:\ProgramData\ssh\"#
            + #"administrators_authorized_keys&apos; is denied._x000D__x000A_</S><S S="Error">At line:12 char:3"#
            + "_x000D__x000A_</S></Objs>"
        #expect(
            text(error)
                == "Add-Content : Access to the path 'C:\\ProgramData\\ssh\\administrators_authorized_keys' is "
                + "denied.\r\nAt line:12 char:3\r\n")
    }

    // _xHHHH_ is a UTF-16 code unit: an underscore, a character XML cannot carry, or half of a pair.
    @Test func decodesTheSerializersEscapes() {
        #expect(PowerShellStandardError.decoded("a_x005F_x0041_b") == "a_x0041_b")
        #expect(PowerShellStandardError.decoded("_x001B_[2J") == "\u{1B}[2J")
        #expect(PowerShellStandardError.decoded("_xD83D__xDE00_") == "😀")
        #expect(PowerShellStandardError.decoded("_x00e9_ _x12G4_ _x12") == "é _x12G4_ _x12")
        #expect(PowerShellStandardError.decoded("_xD83D_") == "\u{FFFD}")
    }

    // Strings inside objects are no lines, and a block cut by the output limit or one XMLParser refuses gives nothing.
    @Test func leavesOutWhatIsNoLine() {
        let nested = Self.objs + #"<Obj S="progress"><MS><S N="Activity">Copying</S></MS></Obj></Objs>"#
        #expect(text("#< CLIXML\r\nreason" + nested) == "reason")
        #expect(text("#< CLIXML\r\nreason" + Self.objs + #"<S S="Error">cut"#) == "reason")
        #expect(text("#< CLIXML\r\nreason" + Self.objs + #"<S S="Error">a</T></Objs>after"#) == "reasonafter")
        let declared = "#< CLIXML\r\n<Objs><!DOCTYPE x [<!ENTITY e \"boom\">]><S>&e;</S></Objs>"
        #expect(text(declared) == "")
    }

    // Without the CLIXML line it is what the program wrote, also when that looks like a block.
    @Test func leavesOtherTextAlone() {
        for written in ["Access is denied.\r\n", "<Objs><S>x</S></Objs>", "", "é\u{1B}[2J"] {
            #expect(text(written) == written)
        }
        #expect(PowerShellStandardError.text(of: Data([0xFF, 0x41])) == "\u{FFFD}A")
    }
}

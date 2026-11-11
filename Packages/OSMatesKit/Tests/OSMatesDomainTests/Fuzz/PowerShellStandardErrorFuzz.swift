import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// Windows PowerShell's standard error as osmatesd reads it from a guest's command: text without the CLIXML line comes
// back as it is, and what comes back is never longer than the text, as entities, escapes and records only shrink
// (ADR-0103).
enum PowerShellStandardErrorFuzz {
    static let objs = #"<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">"#

    static let target = FuzzTarget(
        name: "powershell-stderr", maximumSize: GuestCommand.defaultOutputLimit,
        tokens: [
            "#< CLIXML\r\n", objs, "</Objs>", #"<S S="Error">"#, "</S>", #"<Obj S="progress" RefId="0">"#, "</Obj>",
            "<MS>", "</MS>", "_x000D__x000A_", "_x005F_", "_xD83D_", "&amp;", "&#x1F600;", "<![CDATA[", "]]>",
            "<!DOCTYPE x [<!ENTITY e \"e\">]>", "&e;",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let data = Data(bytes)
        let written = String(decoding: data, as: UTF8.self)
        let text = PowerShellStandardError.text(of: data)
        if !written.contains("#< CLIXML"), text != written {
            fatalError("powershell-stderr: text without the CLIXML line changed")
        }
        guard text.utf8.count <= written.utf8.count else { fatalError("powershell-stderr: the text grew") }
    }

    static var seeds: [FuzzSeed] {
        let progress =
            objs + #"<Obj S="progress" RefId="0"><TN RefId="0"><T>System.Management.Automation.PSCustomObject</T>"#
            + #"<T>System.Object</T></TN><MS><I64 N="SourceId">1</I64><PR N="Record"><AV>Preparing modules for "#
            + #"first use.</AV><AI>0</AI><Nil /><PI>-1</PI><PC>-1</PC><T>Completed</T><SR>-1</SR><SD> </SD></PR>"#
            + "</MS></Obj></Objs>"
        return [
            FuzzSeed(
                "sandbox-reason",
                Array(
                    ("#< CLIXML\r\nthe machine inactivity limit locks Windows after 300 s until it next starts"
                        + progress).utf8)),
            FuzzSeed(
                "error-lines",
                Array(
                    ("#< CLIXML\r\n" + objs + #"<S S="Error">Add-Content : Access to the path &apos;C:\x&apos; is "#
                        + #"denied._x000D__x000A_</S><S S="Error">At line:12 char:3_x000D__x000A_</S></Objs>"#).utf8)),
            FuzzSeed("cut", Array(("#< CLIXML\r\nreason" + objs + #"<S S="Error">cut"#).utf8)),
            FuzzSeed("plain", Array("Access is denied.\r\n".utf8)),
        ]
    }
}

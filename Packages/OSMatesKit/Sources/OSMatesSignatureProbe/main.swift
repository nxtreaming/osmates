import Foundation
import OSMatesPlatform

// AppSignatureTests run it where osmatesd runs; each line in gets whether its app was replaced (ADR-0093 point 2).
let executable = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
let signature = AppSignature(launchPath: AppSignature.launchPath(executable: executable))
func answer(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
answer(signature.own == .replaced ? "replaced" : "build")
while readLine() != nil {
    answer(await signature.isReplaced() ? "replaced" : "current")
}

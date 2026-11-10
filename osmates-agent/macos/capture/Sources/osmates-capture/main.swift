import CaptureCore
import CoreGraphics
import Foundation

// `osmates-capture <interval ms> <max pixels> <credits> <newest full>`, its standard input and output the capture
// connection, started by OSMates Agent's session helper (ADR-0174). While Screen & System Audio Recording isn't allowed
// it exits 77 at once, having read and written nothing, so the agent keeps the connection and says why.
guard let settings = Settings(Array(CommandLine.arguments.dropFirst())) else {
    FileHandle.standardError.write(Data((Settings.usage + "\n").utf8))
    exit(EX_USAGE)
}
guard CGPreflightScreenCaptureAccess() else { exit(EX_NOPERM) }
let engine = Engine(settings: settings)
Display.watch(engine)
engine.run()
CFRunLoopRun()
Engine.logger.error("The main run loop has no source; display reconfigurations go unheard")
dispatchMain()

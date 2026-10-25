import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct GuestProcessTests {
    @Test func refusesAnEmptyUser() {
        #expect(throws: GuestRequestError.emptyUser) { try GuestProcessRequest(["id"], user: "").validate() }
        #expect(throws: GuestRequestError.emptyUser) { try GuestCommand(["id"], user: "").process.validate() }
    }

    @Test func keepsTheDesktopAndTheArchitecture() throws {
        let command = GuestCommand(["winver.exe"], user: "dat", runsOnDesktop: true, architecture: .x64)
        #expect(command.process.runsOnDesktop && command.process.architecture == .x64)
        let request = command.process
        let decoded = try JSONDecoder().decode(GuestProcessRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(try JSONDecoder().decode(GuestCommand.self, from: JSONEncoder().encode(command)) == command)
    }

    @Test func summariesSayWhereTheProgramRuns() {
        let process = GuestProcessRequest(["winver.exe"], runsOnDesktop: true, architecture: .x64)
        #expect(
            JobRequest.execute(machine: "win", process: process, input: nil).summary
                == "Run winver.exe in win on the desktop as x64")
        #expect(
            JobRequest.run(RunRequest(source: "win", process: process)).summary
                == "Run winver.exe in a clone of win on the desktop as x64")
        #expect(
            JobRequest.execute(machine: "dev", process: GuestProcessRequest(["ls"]), input: nil).summary
                == "Run ls in dev")
    }
}

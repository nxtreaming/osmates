import Darwin
import Foundation
import Testing

@testable import OSMatesPlatform

// The Mac as versions.json describes it (ADR-0100 point 8).
@Suite(.timeLimit(.minutes(1))) struct SystemHostFactsTests {
    // id -G, which getgroups(2) would cut to 16 groups.
    static func groups() throws -> [Substring] {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/id")
        process.arguments = ["-G"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
    }

    @Test func describesThisMac() throws {
        let facts = SystemHostFacts().facts()
        #expect(facts.model == SystemHostFacts.string("hw.model") && !facts.model.isEmpty)
        #expect(!facts.chip.isEmpty && facts.memory == ProcessInfo.processInfo.physicalMemory)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #expect(facts.macOS.hasPrefix("\(version.majorVersion).\(version.minorVersion)"))
        #expect(facts.virtualizationVersion?.isEmpty == false)
        let groups = try Self.groups()
        #expect(facts.isAdministrator == groups.contains("80"), "id(1) reads every group: \(groups)")
        #expect(facts.performanceCores + facts.efficiencyCores == ProcessInfo.processInfo.processorCount)
    }

    @Test func namesThePersonsTerms() {
        let terms = SystemHostFacts().personalTerms()
        #expect(terms.home == NSHomeDirectory() && terms.userName == NSUserName())
    }
}

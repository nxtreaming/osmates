import Foundation

// Runs the state probe and reads its report (ADR-0064). The probe exits 1 when a check fails, with its report still
// printed.
enum StateProbe {
    struct SaveReport: Decodable {
        var acceptedRegisters: [String]
        var refusedRegisters: [String]
        var physicalTimer: Bool
        var streamingVectorLength: Int?
        var gicDataBytes: Int?
        var untouchedPagesRead: Int
        var failure: String?
    }

    struct RestoreReport: Decodable {
        var usedPath: String?
        var untouchedPagesRead: Int
        var memoryMatches: Bool
        var mismatches: [String]
        var gicDataRestored: Bool?
        var counterDrift: [Double]
        var physicalAfterVirtual: [Double]
        var failure: String?
        var passed: Bool
    }

    struct ResetReport: Decodable {
        struct Interface: Decodable, Equatable {
            var activePriorities: String
            var runningPriority: String
            var activeInterrupts: String
        }

        struct Case: Decodable {
            var priority: String
            var binaryPoint: Int
            var powerOn: String
            var beforeReset: Interface
            var afterReset: Interface
            var afterPowerOn: Interface
            var takesTheTimer: Bool
            var tookTimer: Bool
        }

        var priorityBits: Int
        var createdWith: Interface?
        var cases: [Case]
        var failure: String?
        var passed: Bool
    }

    // SME's registers, which a Mac without it does not have.
    static let smeRegisters = ["SMPRI_EL1", "SMCR_EL1", "TPIDR2_EL0"]

    static var hasSME: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm.FEAT_SME", &value, &size, nil, 0) == 0 && value == 1
    }

    static func run(_ probe: URL, _ arguments: String...) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = probe
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let deadline = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
        defer { deadline.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

import Foundation
import Metal
import Testing

@testable import MetalProbeCore

// The macOS fixture run holds a guest's and a Mac's report, which test-benchmark.sh feeds benchmark.py.
@Suite struct ReportTests {
    static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appending(path: "benchmark-fixtures/runs/macOS")

    @Test(arguments: ["metal-guest.json", "metal-mac.json"])
    func benchmarkPyReadsWhatTheProbePrints(fixture: String) throws {
        let data = try Data(contentsOf: Self.fixtures.appending(path: fixture))
        let report = try JSONDecoder().decode(MetalReport.self, from: data)
        let printed = try JSONSerialization.jsonObject(with: report.json()) as? NSDictionary
        #expect(printed == (try JSONSerialization.jsonObject(with: data) as? NSDictionary))
    }

    @Test func aSampleWithoutGPUTimeSaysNull() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(Timing(wallMilliseconds: 1.5, gpuMilliseconds: nil))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text == #"{"gpuMilliseconds":null,"wallMilliseconds":1.5}"#)
    }

    @Test func familiesHaveTheSDKsRawValues() {
        let current: [String: MTLGPUFamily] = [
            "apple1": .apple1, "apple2": .apple2, "apple3": .apple3, "apple4": .apple4, "apple5": .apple5,
            "apple6": .apple6, "apple7": .apple7, "apple8": .apple8, "apple9": .apple9, "apple10": .apple10,
            "apple11": .apple11, "metal3": .metal3, "metal4": .metal4,
        ]
        let table = Dictionary(uniqueKeysWithValues: GPUFamilies.all.map { ($0.name, $0.rawValue) })
        for (name, family) in current {
            #expect(table[name] == family.rawValue, "\(name)")
        }
    }

    // benchmark.py's FAMILY takes these names and no others.
    @Test func familyNamesAreUniqueAndOfFourKinds() {
        let names = GPUFamilies.all.map(\.name)
        #expect(Set(names).count == names.count)
        for name in names {
            #expect(name.wholeMatch(of: /(apple|mac|common|metal)[0-9]{1,2}/) != nil, "\(name)")
        }
    }
}

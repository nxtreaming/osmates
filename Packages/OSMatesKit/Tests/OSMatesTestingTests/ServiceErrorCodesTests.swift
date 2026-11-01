import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A failure's code is its case's synthesized Codable key, as the audit trail records it (ADR-0130).
@Suite struct ServiceErrorCodesTests {
    @Test func everySampleIsListedUnderTheKeyItEncodesAs() throws {
        for code in ServiceError.EncodedCase.allCases {
            let samples = ServiceErrorSamples.samples(of: code)
            #expect(!samples.isEmpty, "\(code)")
            for error in samples {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(error)) as? [String: Any]
                #expect(object.map { Array($0.keys) } == [code.rawValue], "\(error)")
                #expect(error.encodedCase == code)
                #expect(error.caseName == code.rawValue)
                #expect(error.explanation.code == code.rawValue)
            }
        }
    }
}

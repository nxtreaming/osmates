import Foundation
import XPC

@testable import OSMatesXPC

// Messages of the tests' one build.
extension MessageEnvelope {
    static let testBuild = "aaaa1111"

    static func encode(_ body: some Encodable, attachment: xpc_object_t? = nil) throws -> XPCDictionary {
        try encode(body, attachment: attachment, build: testBuild)
    }
}

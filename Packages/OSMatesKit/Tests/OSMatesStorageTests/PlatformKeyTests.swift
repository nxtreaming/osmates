import Foundation
import Security
import Testing

@testable import OSMatesStorage

@Suite struct PlatformKeyTests {
    @Test func makesASelfSignedCertificateThatSecurityTrustsAsItsOwnAnchor() throws {
        let start = Date(timeIntervalSince1970: 1_791_460_800)
        let der = try PlatformKey.certificate(commonName: "OSMates Platform Key test", from: start)
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        #expect(SecCertificateCopySubjectSummary(certificate) as String? == "OSMates Platform Key test")
        let key = try #require(SecCertificateCopyKey(certificate))
        let attributes = SecKeyCopyAttributes(key) as? [CFString: Any]
        #expect(attributes?[kSecAttrKeyType] as? String == kSecAttrKeyTypeRSA as String)
        #expect(attributes?[kSecAttrKeySizeInBits] as? Int == 2048)

        // The certificate verifies with its own key, a year into its 20.
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
        let evaluated = try #require(trust)
        #expect(SecTrustSetAnchorCertificates(evaluated, [certificate] as CFArray) == errSecSuccess)
        #expect(SecTrustSetVerifyDate(evaluated, (start + 365 * 86400) as CFDate) == errSecSuccess)
        var error: CFError?
        #expect(SecTrustEvaluateWithError(evaluated, &error), "\(String(describing: error))")
        #expect(SecTrustSetVerifyDate(evaluated, (start + 21 * 365 * 86400) as CFDate) == errSecSuccess)
        #expect(!SecTrustEvaluateWithError(evaluated, nil), "expired after 20 years")
    }

    @Test func makesADifferentKeyEveryTime() throws {
        let first = try PlatformKey.certificate(commonName: "a")
        let second = try PlatformKey.certificate(commonName: "a")
        #expect(first != second)
    }
}

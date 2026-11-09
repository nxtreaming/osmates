import Foundation
import Testing

@testable import OSMatesDomain

// What a worker holds of its grants, where the service's connection may arrive, and the proxy's records (ADR-0160).
@Suite struct CredentialRoutesTests {
    @Test func namesTheRevocationListOnTheGateway() {
        #expect(
            CredentialRoutes.revocationURL(gateway: IPAddress("192.168.64.1")!)
                == "http://192.168.64.1:49152/osmates/authority.crl")
        #expect(
            CredentialRoutes.revocationURL(gateway: IPAddress("fd00::1")!)
                == "http://[fd00::1]:49152/osmates/authority.crl")
    }

    @Test func routesExactHostsAndPorts() {
        let routes = CredentialRoutes(
            port: 49_200,
            hosts: [CredentialHost(name: "github.com"), CredentialHost(name: "api.github.com", port: 8443)],
            authority: Data(), revocationList: Data())
        #expect(routes.hosts.first?.name == "api.github.com", "sorted")
        #expect(routes.routes(CredentialHost(name: "github.com")))
        #expect(!routes.routes(CredentialHost(name: "github.com", port: 8443)))
        #expect(!routes.routes(CredentialHost(name: "gist.github.com")))
        #expect(routes.ports == [443, 8443])
    }

    @Test func theServiceArrivesOnlyWhereTheFilterWouldLetTheGuest() throws {
        let open = EgressPolicy(mode: .open)
        #expect(open.allowsUpstream(IPAddress("140.82.112.3")!))
        #expect(!open.allowsUpstream(IPAddress("127.0.0.1")!))
        #expect(!open.allowsUpstream(IPAddress("0.0.0.0")!))
        #expect(!open.allowsUpstream(IPAddress("::1")!))
        #expect(!open.allowsUpstream(IPAddress("fe80::1")!))
        let allowlist = EgressPolicy(
            mode: .allowlist, rules: [try EgressRule("github.com"), try EgressRule("10.1.0.0/16")])
        #expect(allowlist.allowsUpstream(IPAddress("140.82.112.3")!))
        #expect(allowlist.allowsUpstream(IPAddress("10.1.2.3")!))
        #expect(!allowlist.allowsUpstream(IPAddress("10.2.0.1")!))
        #expect(!allowlist.allowsUpstream(IPAddress("192.168.1.10")!))
        #expect(!EgressPolicy.blocked.allowsUpstream(IPAddress("140.82.112.3")!))
    }

    @Test func anAddressTravelsAsItsText() throws {
        let encoded = try JSONEncoder().encode([IPAddress("fd00::1")!, IPAddress("192.168.64.1")!])
        #expect(String(decoding: encoded, as: UTF8.self) == #"["fd00::1","192.168.64.1"]"#)
        #expect(
            try JSONDecoder().decode([IPAddress].self, from: encoded).map(\.description) == ["fd00::1", "192.168.64.1"])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([IPAddress].self, from: Data(#"["host"]"#.utf8))
        }
    }

    @Test func aProxyRecordKeepsNoQuery() throws {
        let record = EgressRecord.credential(
            host: CredentialHost(name: "api.github.com"), method: "GET", target: "/user?access_token=osm_x",
            status: 200,
            credentials: ["gh"], decision: .allowed, reason: .credential, bytesOut: 0, bytesIn: 12, redactions: 1,
            misplaced: ["field x-token"], machine: VirtualMachineID())
        #expect(record.type == .credential)
        #expect(record.target == "/user")
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        #expect(json.contains(#""type":"credential""#))
        #expect(json.contains(#""redactions":1"#))
        #expect(!json.contains("access_token"))
        #expect(record.summary.contains("credential GET api.github.com:443/user 200 with gh allowed"))
    }
}

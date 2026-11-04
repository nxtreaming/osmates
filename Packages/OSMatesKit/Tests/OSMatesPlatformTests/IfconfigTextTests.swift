import Foundation
import OSMatesTesting
import Testing

@Suite struct IfconfigTextTests {
    static let text = """
        lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
        \tinet 127.0.0.1 netmask 0xff000000
        \tinet6 ::1 prefixlen 128
        bridge100: flags=8a63<UP,BROADCAST,SMART,RUNNING,ALLMULTI,SIMPLEX,MULTICAST> mtu 1500
        \toptions=3<RXCSUM,TXCSUM>
        \tether 3e:22:fb:12:34:64
        \tinet 192.168.64.1 netmask 0xffffff00 broadcast 192.168.64.255
        \tinet6 fe80::3c22:fbff:fe12:3464%bridge100 prefixlen 64 scopeid 0x16
        \tinet6 fdc4:1b2c:3d4e::1 prefixlen 64
        bridge101: flags=8a63<UP,BROADCAST,SMART,RUNNING,ALLMULTI,SIMPLEX,MULTICAST> mtu 1500
        \tinet 192.168.66.1 netmask 0xffffff00 broadcast 192.168.66.255
        \tinet6 fd00:1::1 prefixlen 64

        """

    @Test func theBridgesIPv6AddressesComeFromItsTabbedLines() {
        #expect(IfconfigText.ipv6(onInterfaceHolding: "192.168.64.1", in: Self.text) == ["fdc4:1b2c:3d4e::1"])
        #expect(IfconfigText.ipv6(onInterfaceHolding: "192.168.66.1", in: Self.text) == ["fd00:1::1"])
        #expect(IfconfigText.ipv6(onInterfaceHolding: "192.168.65.1", in: Self.text).isEmpty)
        #expect(IfconfigText.ipv6(onInterfaceHolding: "192.168.64", in: Self.text).isEmpty, "a whole address only")
    }
}

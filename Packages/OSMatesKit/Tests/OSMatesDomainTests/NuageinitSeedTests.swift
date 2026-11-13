import Foundation
import Testing

@testable import OSMatesDomain

// What FreeBSD's nuageinit reads from the cidata disc at the image's first boot (nuageinit(7), ADR-0207).
@Suite struct NuageinitSeedTests {
    let seed = NuageinitSeed(
        instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff", hostname: "bsd", user: "dat",
        authorizedKeys: ["ssh-ed25519 AAAAC3Nza dat@mac", "ssh-ed25519 AAAAC3Nzb work"],
        nameservers: [IPv4Address("192.168.50.1")!, IPv4Address("1.1.1.1")!])

    // NoCloud's two files; no network-config, so the image's own DHCP on every interface stays, and nothing of the
    // guest agent.
    @Test func namesTheNoCloudFilesAlone() {
        #expect(Set(seed.files.keys) == ["meta-data", "user-data"])
        #expect(seed.files["meta-data"] == seed.metaData && seed.files["user-data"] == seed.userData)
        #expect(MachineSeed.nuageinit(seed).files == seed.files)
        #expect(!MachineSeed.nuageinit(seed).carriesGuestAgent)
    }

    @Test func metaDataGivesTheInstanceAndHostName() {
        #expect(
            seed.metaData == """
                instance-id: "6f9619ff-8b86-d011-b42d-00c04fc964ff"
                local-hostname: "bsd"

                """)
    }

    // One #cloud-config document: the account in wheel with no password and the keys, password logins off, and the
    // Mac's DNS servers before DHCP's through resolvconf.conf. `users` names no `default`, so the image's freebsd
    // account with its known password is not made.
    @Test func userDataMakesTheAccountAndNothingElse() {
        #expect(
            seed.userData == """
                #cloud-config
                users:
                  - name: "dat"
                    shell: "/bin/sh"
                    groups: ["wheel"]
                    passwd: "*"
                    ssh_authorized_keys: ["ssh-ed25519 AAAAC3Nza dat@mac", "ssh-ed25519 AAAAC3Nzb work"]
                ssh_pwauth: false
                write_files:
                  - path: "/etc/resolvconf.conf"
                    content: "name_servers=\\"192.168.50.1 1.1.1.1\\"\\n"
                    permissions: "0644"

                """)
        #expect(!seed.userData.contains("default") && !seed.userData.contains("MIME"))
        #expect(!seed.userData.contains("locked") && !seed.userData.contains("sudo"))
    }

    @Test func leavesOutWhatItHasNone() {
        let bare = NuageinitSeed(instanceID: "i", hostname: "bsd", user: "dat")
        #expect(!bare.userData.contains("ssh_authorized_keys") && !bare.userData.contains("write_files"))
        #expect(bare.userData.hasSuffix("    passwd: \"*\"\nssh_pwauth: false\n"))
    }

    // Every value is a double-quoted scalar, so a name or key cannot add a key of its own.
    @Test func quotesWhatItIsGiven() {
        let odd = NuageinitSeed(
            instanceID: "i", hostname: "bsd", user: "dat", authorizedKeys: ["ssh-ed25519 AAAA x\"\nsudo: ALL"])
        #expect(odd.userData.contains(#"["ssh-ed25519 AAAA x\"\nsudo: ALL"]"#))
        #expect(!odd.userData.contains("\nsudo: ALL"))
    }
}

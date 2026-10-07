import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct CloudInitSeedTests {
    let seed = CloudInitSeed(
        instanceID: "6f9619ff-8b86-d011-b42d-00c04fc964ff",
        hostname: "dev",
        user: "dat",
        authorizedKeys: ["ssh-ed25519 AAAAC3Nza dat@mac"],
        macAddress: MACAddress("02:05:a7:de:00:01")!,
        nameservers: [IPv4Address("192.168.50.1")!]
    )

    @Test func namesTheThreeNoCloudFiles() {
        #expect(Set(seed.files.keys) == ["meta-data", "user-data", "network-config"])
    }

    @Test func metaDataGivesTheInstanceAndHostName() {
        #expect(
            seed.metaData == """
                instance-id: "6f9619ff-8b86-d011-b42d-00c04fc964ff"
                local-hostname: "dev"

                """)
    }

    @Test func userDataCreatesTheUser() {
        let expected = """
            #cloud-config
            users:
              - name: "dat"
                shell: "/bin/bash"
                sudo: "ALL=(ALL) NOPASSWD:ALL"
                lock_passwd: true
                ssh_authorized_keys: ["ssh-ed25519 AAAAC3Nza dat@mac"]
            write_files:

            """
        #expect(seed.userData.hasPrefix(expected))
    }

    // cloud-init runs per-boot scripts in name order, so the installer runs before the readiness script.
    @Test func userDataInstallsTheAgentAndThenReportsReadiness() {
        let files = seed.userData.components(separatedBy: "write_files:\n")[1]
        let expected = """
              - path: "/etc/systemd/system/osmates-agent.service"
                permissions: "0644"
                content: \(YAML.render(.string(CloudInitSeed.agentUnit)))\
              - path: "/var/lib/cloud/scripts/per-boot/osmates-agent"
                permissions: "0755"
                content: \(YAML.render(.string(CloudInitSeed.agentInstallScript)))\
              - path: "/var/lib/cloud/scripts/per-boot/osmates-ready"
                permissions: "0755"
                content: "#!/bin/sh\\necho \\"OSMATES-READY $(hostname -I)\\" > /dev/hvc0\\n"

            """
        #expect(files == expected)
        #expect(CloudInitSeed.agentInstallScriptPath < CloudInitSeed.readyScriptPath)
        #expect(CloudInitSeed.agentUnit.contains("ExecStart=/usr/local/bin/osmates-agent\n"))
        #expect(CloudInitSeed.agentInstallScript.contains("$mount_point/osmates-agent"))
    }

    @Test func networkConfigMatchesTheDeviceAndAddsNameServers() {
        #expect(
            seed.networkConfig == """
                version: 2
                ethernets:
                  primary:
                    match:
                      macaddress: "02:05:a7:de:00:01"
                    dhcp4: true
                    nameservers:
                      addresses: ["192.168.50.1"]

                """)
    }

    @Test func leavesOutWhatIsNotGiven() {
        var plain = seed
        plain.authorizedKeys = []
        plain.nameservers = []
        #expect(!plain.userData.contains("ssh_authorized_keys"))
        #expect(!plain.networkConfig.contains("nameservers"))
    }

    @Test func quotesEveryStringSoNoValueChangesTheStructure() {
        let text = YAML.render(.map([("key", .string("a\"b\\c\nd: [e]\u{1}"))]))
        #expect(text == #"key: "a\"b\\c\nd: [e]\u0001""# + "\n")
    }

    @Test func rendersNestedListsOfMaps() {
        let text = YAML.render(
            .map([("items", .list([.map([("a", .integer(1)), ("b", .list([]))]), .map([("c", .bool(false))])]))]))
        #expect(
            text == """
                items:
                  - a: 1
                    b: []
                  - c: false

                """)
    }
}

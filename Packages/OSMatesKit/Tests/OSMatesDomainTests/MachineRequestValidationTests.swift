import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

struct MachineRequestValidationTests {
    let host = HostCapacity(
        processorCount: 10, memorySize: 32 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))

    func problems(
        _ request: MachineRequest, template: MachineTemplate = .windows, freeSpace: UInt64? = nil,
        taken: [String] = []
    ) -> [MachineRequestProblem] {
        request.problems(
            template: template, host: host, freeSpace: freeSpace, taken: MachineNameIndex(taken: taken))
    }

    func windows(_ name: String = "win", hostName: String? = nil) -> MachineRequest {
        var request = MachineRequest(template: .windows, name: name, hostName: hostName)
        request.password = "secret"
        request.installationFileName = "Win11_Arm64.iso"
        return request
    }

    func linux(_ name: String = "dev") -> MachineRequest {
        MachineRequest(template: MachineTemplate.named("debian-13")!, name: name)
    }

    func mac(password: String? = "secret", file: String? = nil) -> MachineRequest {
        var request = MachineRequest(template: .macOS, name: "mac")
        request.password = password
        request.installationFileName = file
        return request
    }

    func image(_ version: String) -> RestoreImage {
        RestoreImage(
            url: URL(filePath: "/tmp/restore.ipsw"), build: "26A434", version: version, minimumCPUCount: 2,
            minimumMemorySize: 4 << 30)
    }

    // ADR-0090: a disk image is one file, or one https URL with a checksum; user-data is for Linux.
    @Test func takesOneDiskImageByFileOrHTTPSURLWithAChecksum() throws {
        var request = MachineRequest(template: .linuxImage, name: "web")
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.imageRequired])
        request.installationFileName = "alpine.qcow2"
        #expect(problems(request, template: .linuxImage).isEmpty)
        request.imageURL = URL(string: "https://dl.example/alpine.qcow2")
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.imageRequired], "both")
        request.installationFileName = nil
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.checksumRequired(offered: nil)])
        request.checksum = try ImageChecksum(parsing: "sha256:" + String(repeating: "a", count: 64))
        #expect(problems(request, template: .linuxImage).isEmpty)
        request.imageURL = URL(string: "http://dl.example/alpine.qcow2")
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.imageNotHTTPS])
        request.imageURL = URL(string: "https://me:secret@dl.example/alpine.qcow2")
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.imageURLHasCredentials])
        request.imageURL = URL(string: "https://dl.example/alpine.qcow2")
        request.checksum = .digest(FileDigest(algorithm: .sha256, hex: "abc"))
        #expect(problems(request, template: .linuxImage).map(\.reason) == [.checksumInvalid])
    }

    // ADR-0204: Linux from an ISO takes the ISO's path and no user-data, Secure Boot or locale; no other template
    // starts with a disc.
    @Test func linuxFromAnISOTakesItsDiscAlone() throws {
        var request = MachineRequest(template: .linuxISO, name: "any")
        #expect(problems(request, template: .linuxISO).map(\.reason) == [.discRequired])
        request.disc = URL(filePath: "/Users/me/Downloads/linux-arm64.iso")
        #expect(problems(request, template: .linuxISO).isEmpty)
        request.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        request.secureBoot = true
        #expect(
            Set(problems(request, template: .linuxISO).map(\.reason)) == [
                .userDataNotForSystem, .secureBootNotForSystem,
            ])
        var other = linux()
        other.disc = request.disc
        #expect(problems(other, template: MachineTemplate.named("debian-13")!).map(\.reason) == [.discNotForTemplate])
        #expect(MachineRequestProblem(.installationFile, .discRequired).description.contains("arm64 ISO"))
    }

    @Test func refusesAURLAndUserDataWhereTheyDoNotGo() throws {
        var request = linux()
        request.imageURL = URL(string: "https://dl.example/alpine.qcow2")
        #expect(
            problems(request, template: MachineTemplate.named("debian-13")!).map(\.reason) == [.imageURLNotForTemplate])
        var windows = windows()
        windows.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        #expect(problems(windows).map(\.reason) == [.userDataNotForSystem])
        var mac = mac()
        mac.userData = windows.userData
        #expect(problems(mac, template: .macOS).contains(MachineRequestProblem(.userData, .userDataNotForSystem)))
        var debian = linux()
        debian.userData = windows.userData
        #expect(problems(debian, template: MachineTemplate.named("debian-13")!).isEmpty)
    }

    @Test func warnsThatTheDiskTakesTheImagesSize() {
        var request = MachineRequest(template: .linuxImage, name: "web")
        request.installationFileName = "rocky.qcow2"
        request.diskSize = 8 << 30
        let found = request.problems(template: .linuxImage, host: host, imageSize: (10 << 30) + 1)
        #expect(found == [MachineRequestProblem(.diskSize, .diskSmallerThanImage(size: (10 << 30) + (1 << 20)))])
        #expect(found.first?.severity == .warning)
        #expect(request.problems(template: .linuxImage, host: host, imageSize: 3 << 30).isEmpty)
    }

    // ADR-0233: a creation that ends as a template never starts; any other may ask to.
    @Test func refusesAStartForACreationThatEndsAsATemplate() throws {
        var agents = MachineRequest(template: try #require(MachineTemplate.named(AgentTemplate.image)), name: "agents")
        agents.start = CreationStart()
        #expect(
            problems(agents, template: try #require(MachineTemplate.named(AgentTemplate.image)))
                .contains(MachineRequestProblem(.start, .startNotForTemplate)))
        var dev = linux()
        dev.start = CreationStart()
        let debian = try #require(MachineTemplate.named("debian-13"))
        #expect(!problems(dev, template: debian).contains { $0.field == .start })
    }

    @Test func acceptsTheTemplateDefaults() {
        #expect(problems(windows()).isEmpty)
        #expect(problems(linux(), template: MachineTemplate.named("debian-13")!).isEmpty)
        #expect(problems(mac(), template: .macOS).isEmpty)
    }

    // The newest restore image of a macOS 27 host makes the account in its set-up boot (ADR-0080).
    @Test func theNewestMacOSNeedsAPassword() {
        for password in [nil, ""] {
            #expect(
                problems(mac(password: password), template: .macOS) == [
                    MachineRequestProblem(.password, .passwordRequired)
                ])
        }
        #expect(mac(password: nil).needsPassword(template: .macOS, restoreImage: nil, host: host.macOS))
        #expect(!linux().needsPassword(template: .named("debian-13")!, restoreImage: nil, host: host.macOS))
        #expect(windows().needsPassword(template: .windows, restoreImage: nil, host: host.macOS))
    }

    // A Mac older than macOS 27 sets up no macOS machine: Setup Assistant asks for the account (ADR-0221).
    @Test func aMacBeforeMacOS27AsksNoMacPassword() {
        var older = host
        older.macOS = .floor
        #expect(!mac(password: nil).needsPassword(template: .macOS, restoreImage: nil, host: older.macOS))
        #expect(
            mac(password: nil).problems(template: .macOS, host: older, restoreImage: image("27.1")).isEmpty)
        #expect(windows().needsPassword(template: .windows, restoreImage: nil, host: older.macOS))
    }

    @Test func aHandedIPSWIsCheckedOnceItsVersionIsKnown() {
        let handed = mac(password: nil, file: "UniversalMac_27.0.1.ipsw")
        #expect(problems(handed, template: .macOS).isEmpty, "at begin, the IPSW's version is not known yet")
        #expect(
            handed.problems(template: .macOS, host: host, restoreImage: image("27.0.1"))
                == [MachineRequestProblem(.password, .passwordRequired)])
        #expect(handed.problems(template: .macOS, host: host, restoreImage: image("26.6")).isEmpty)
        #expect(mac(file: "a.ipsw").problems(template: .macOS, host: host, restoreImage: image("27.0.1")).isEmpty)
    }

    // The worker hands the password to sudo as one line.
    @Test func refusesALineBreakInThePassword() {
        for password in ["sec\nret", "sec\rret", "secret\r\n"] {
            #expect(
                problems(mac(password: password), template: .macOS)
                    == [MachineRequestProblem(.password, .passwordHasLineBreak)])
            var request = windows()
            request.password = password
            #expect(problems(request) == [MachineRequestProblem(.password, .passwordHasLineBreak)])
        }
    }

    // A name is free text in one line; the host name made from it needs no check (ADR-0235).
    @Test func refusesWhatIsNoName() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        let refused: [(String, MachineName.Problem)] = [
            ("", .empty), ("a/b", .separator), ("a:b", .separator), (String(repeating: "a", count: 65), .tooLong),
            ("a\u{202E}b", .hiddenCharacters), (VirtualMachineID().description, .identifier),
        ]
        for (name, problem) in refused {
            #expect(
                problems(linux(name), template: debian) == [MachineRequestProblem(.name, .name(problem))], "\(name)")
        }
        for name in ["Dev", "dev_1", "Máy ảo của tôi", "開発マシン", String(repeating: "a", count: 64)] {
            #expect(problems(linux(name), template: debian).isEmpty, "\(name)")
        }
    }

    // One namespace: a name compares with every name and host name, without regard to case (ADR-0235 point 4).
    @Test func refusesANameAnotherMachineHasInEitherForm() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        #expect(
            problems(linux("dev"), template: debian, taken: ["dev"]) == [
                MachineRequestProblem(.name, .nameTaken("dev"))
            ])
        #expect(
            problems(linux("DEV"), template: debian, taken: ["dev"]) == [
                MachineRequestProblem(.name, .nameTaken("DEV"))
            ])
        var request = linux("Web")
        request.hostName = "dev"
        #expect(
            problems(request, template: debian, taken: ["dev"]) == [MachineRequestProblem(.hostName, .nameTaken("dev"))]
        )
    }

    @Test func refusesHostNamesThatAreNotDNSLabels() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        for hostName in ["Dev", "dev_1", "-dev", "dev-", String(repeating: "a", count: 64)] {
            var request = linux("Dev")
            request.hostName = hostName
            #expect(problems(request, template: debian) == [MachineRequestProblem(.hostName, .hostNameNotALabel)])
        }
    }

    // Windows from an ISO takes the host name as its computer name (ADR-0024, ADR-0235).
    @Test func refusesLongOrAllDigitWindowsHostNames() {
        #expect(
            problems(windows(hostName: "a-name-too-long1"))
                == [MachineRequestProblem(.hostName, .windowsHostNameTooLong(maximum: 15))])
        #expect(problems(windows(hostName: "2026")) == [MachineRequestProblem(.hostName, .windowsHostNameAllDigits)])
        #expect(problems(windows(hostName: "a-name-of-fifte")).isEmpty)
        #expect(problems(windows("A Name Too Long For A PC")).isEmpty, "the host name made from it fits")
    }

    @Test func requiresAWindowsPassword() {
        for password in [nil, ""] {
            var request = windows()
            request.password = password
            #expect(problems(request) == [MachineRequestProblem(.password, .passwordRequired)])
        }
        var mac = MachineRequest(template: .macOS, name: "mac")
        mac.password = "abc"
        #expect(problems(mac, template: .macOS) == [MachineRequestProblem(.password, .passwordTooShort(minimum: 4))])
    }

    @Test func refusesPasswordsAUSLayoutCannotType() {
        var request = windows()
        request.password = "mật khẩu"
        #expect(problems(request) == [MachineRequestProblem(.password, .passwordNotTypeable)])
    }

    @Test func boundsCPUsAndMemoryByTheTemplatesEngine() {
        var request = windows()
        request.cpuCount = 1
        request.memorySize = 2 << 30
        #expect(
            problems(request) == [
                MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: 2)),
                MachineRequestProblem(.memorySize, .tooLittleMemory(minimum: 4 << 30)),
            ])
        // The engine has the Mac's processors and memory.
        request.cpuCount = 11
        request.memorySize = 33 << 30
        #expect(
            problems(request) == [
                MachineRequestProblem(.cpuCount, .tooManyCPUs(maximum: 10)),
                MachineRequestProblem(.memorySize, .tooMuchMemory(maximum: 32 << 30)),
            ])
        // Virtualization.framework has its own ranges.
        var mac = self.mac()
        mac.memorySize = 30 << 30
        #expect(
            problems(mac, template: .macOS) == [MachineRequestProblem(.memorySize, .tooMuchMemory(maximum: 28 << 30))])
        let demanding = RestoreImage(
            url: URL(filePath: "/restore.ipsw"), build: "27A1", version: "27.1", minimumCPUCount: 6,
            minimumMemorySize: 12 << 30)
        #expect(
            self.mac().problems(template: .macOS, host: host, restoreImage: demanding)
                == [
                    MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: 6)),
                    MachineRequestProblem(.memorySize, .tooLittleMemory(minimum: 12 << 30)),
                ])
    }

    @Test func refusesMemoryNotInWholeMebibytes() {
        var request = windows()
        request.memorySize = (3 << 30) + 1024
        #expect(problems(request) == [MachineRequestProblem(.memorySize, .memoryNotInMebibytes)])
    }

    @Test func refusesMemoryAboveTheMacs() {
        let small = HostCapacity(
            processorCount: 10, memorySize: 16 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(64 << 30)))
        var request = linux()
        request.memorySize = 20 << 30
        #expect(
            request.problems(template: .named("debian-13")!, host: small) == [
                MachineRequestProblem(.memorySize, .tooMuchMemory(maximum: 16 << 30))
            ])
    }

    @Test func refusesDisksOutsideTheLimitsOrNotIn512ByteBlocks() {
        var request = windows()
        request.diskSize = 32 << 30
        #expect(problems(request) == [MachineRequestProblem(.diskSize, .diskTooSmall(minimum: 64 << 30))])
        request.diskSize = (64 << 30) + 100
        #expect(problems(request) == [MachineRequestProblem(.diskSize, .diskNotInBlocks)])
        request.diskSize = MachineConfiguration.maximumDiskSize + (1 << 30)
        #expect(
            problems(request) == [
                MachineRequestProblem(.diskSize, .diskTooLarge(maximum: MachineConfiguration.maximumDiskSize))
            ])
        var fedora = MachineRequest(template: .named("fedora-44")!, name: "dev")
        fedora.diskSize = 4 << 30
        #expect(
            problems(fedora, template: .named("fedora-44")!) == [
                MachineRequestProblem(.diskSize, .diskTooSmall(minimum: 5 << 30))
            ])
    }

    @Test func refusesADisplayOutsideTheRuleAndAMissingFile() {
        var request = windows()
        request.display = DisplaySpec(width: 1000, height: 700)
        request.installationFileName = nil
        let found = problems(request)
        #expect(found.map(\.field) == [.display, .installationFile])
        #expect(found.allSatisfy { $0.severity == .error })
    }

    @Test func warnsWhenMemoryLeavesTheMacLessThan4GiB() {
        var request = windows()
        request.memorySize = 30 << 30
        let found = problems(request)
        #expect(found == [MachineRequestProblem(.memorySize, .memoryLeavesTheMacLittle(left: 2 << 30))])
        #expect(found.first?.severity == .warning)
        request.memorySize = 28 << 30
        #expect(problems(request).isEmpty)
    }

    @Test func warnsWhenTheDiskCanOutgrowTheVolume() {
        let found = problems(windows(), freeSpace: 50 << 30)
        #expect(found == [MachineRequestProblem(.diskSize, .diskLargerThanFreeSpace(available: 50 << 30))])
        #expect(found.first?.severity == .warning)
        #expect(problems(windows(), freeSpace: 64 << 30).isEmpty)
    }

    @Test func reportsEveryProblemWithItsFieldAndSeverity() {
        var request = MachineRequest(template: .windows, name: "Not/Valid")
        request.cpuCount = 1
        request.memorySize = 30 << 30
        request.diskSize = 10 << 30
        let found = problems(request)
        #expect(found.map(\.field) == [.name, .password, .cpuCount, .memorySize, .diskSize, .installationFile])
        #expect(found.map(\.severity) == [.error, .error, .error, .warning, .error, .error])
        #expect(found.allSatisfy { !$0.description.isEmpty })
    }

    // A Windows ISO's refusal lands on its file, and each choice's on its own field (ADR-0115).
    @Test func windowsMediaAndChoicesHaveTheirFields() {
        var request = windows()
        let refused = request.problems(
            template: .windows, host: host, media: .unsuitable(.architecture(9, evaluation: false)))
        #expect(
            refused == [MachineRequestProblem(.installationFile, .unsuitableMedia(.architecture(9, evaluation: false)))]
        )
        request.windows = WindowsChoices(edition: "home")
        request.locale = LocaleChoices(region: "xx-YY", keyboards: ["0000FFFF"], timeZone: "Mars/Base")
        let media = WindowsMediaReading.media(
            WindowsMedia(
                imageFile: .wim,
                images: [
                    WindowsImage(index: 1, editionID: "Core", build: 26300, languages: ["en-US"]),
                    WindowsImage(index: 3, editionID: "Professional", build: 26300, languages: ["en-US"]),
                ]))
        let found = request.problems(template: .windows, host: host, media: media)
        #expect(found.map(\.field) == [.productKey, .region, .keyboard, .timeZone])
        #expect(found.allSatisfy { $0.severity == .error && !$0.description.isEmpty })
        #expect(request.problems(template: .windows, host: host).isEmpty, "the ISO is read by osmatesd")
        // An agent's machine takes US unless its request names keyboards.
        request.windows = WindowsChoices(edition: "pro")
        request.locale = nil
        request.creator = "claude"
        #expect(request.problems(template: .windows, host: host, media: media).isEmpty)
    }

    @Test func windowsChoicesAreForWindows() {
        var request = linux()
        request.windows = WindowsChoices(edition: "pro")
        #expect(
            problems(request, template: MachineTemplate.named("debian-13")!) == [
                MachineRequestProblem(.edition, .windowsChoicesNotForSystem)
            ])
        request.windows = nil
        request.productKey = "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY"
        #expect(
            problems(request, template: MachineTemplate.named("debian-13")!) == [
                MachineRequestProblem(.edition, .windowsChoicesNotForSystem)
            ])
    }
}

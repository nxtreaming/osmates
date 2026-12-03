import Foundation
import Testing

@testable import OSMatesDomain

// The template for Xcode work: the catalog's macos-xcode, what its request needs, and the steps of its Xcode boot
// (ADR-0179).
@Suite(.timeLimit(.minutes(1))) struct XcodeTemplateTests {
    static let host = HostCapacity(
        processorCount: 10, memorySize: 32 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
    static let xcode = XcodeApp(path: "/Applications/Xcode.app", version: "27.1", build: "27A9275")
    static let source = "/Volumes/osmates/Xcode"

    static func request(_ xcode: XcodeRequest? = XcodeRequest(agreesToLicense: true)) -> MachineRequest {
        var request = MachineRequest(template: .macOSXcode, name: "xcode")
        request.password = "secret"
        request.xcode = xcode
        return request
    }

    static func problems(_ request: MachineRequest, restoreImage: RestoreImage? = nil) -> [MachineRequestProblem] {
        request.problems(template: .macOSXcode, host: host, restoreImage: restoreImage)
    }

    @Test func theCatalogsMacOSXcodeIsAMacOSCreationThatBecomesATemplate() throws {
        let template = try #require(MachineTemplate.named(MachineTemplate.macOSXcodeID))
        #expect(template.system == .macOS && template.engine == .virtualization && template.source == .restoreImage)
        #expect(template.becomesTemplate && template.setsUpXcode && template.takesPassword && template.takesLocale)
        #expect(template.display == MachineTemplate.macOS.display)
        #expect(template.minimums.diskSize > MachineTemplate.macOS.minimums.diskSize, "Xcode and the Simulator too")
        #expect(template.installedSize > MachineTemplate.macOS.installedSize)
        #expect(MachineTemplate.catalog().filter(\.setsUpXcode).map(\.id) == [MachineTemplate.macOSXcodeID])
        #expect(MachineTemplate.named(RestoreImage.catalogID)?.setsUpXcode == false)
    }

    @Test func aRequestNeedsTheAgreementToXcodesLicense() {
        #expect(Self.problems(Self.request()).isEmpty)
        #expect(Self.problems(Self.request(nil)).map(\.reason) == [.xcodeLicenseNotAgreed])
        #expect(Self.problems(Self.request(XcodeRequest())).map(\.reason) == [.xcodeLicenseNotAgreed])
        #expect(Self.problems(Self.request(nil)).map(\.field) == [.xcode])
    }

    @Test func theXcodeIsAnAbsoluteAppPath() {
        for path in ["/Applications", "/Applications/Xcode", "/", "/Applications/Xcode.app/../Other.app"] {
            let request = Self.request(XcodeRequest(app: URL(filePath: path), agreesToLicense: true))
            #expect(Self.problems(request).map(\.reason) == [.xcodeNotAnApp(path)], "\(path)")
        }
        let beta = Self.request(
            XcodeRequest(
                app: URL(filePath: "/Applications/Xcode-beta.app/", directoryHint: .isDirectory),
                agreesToLicense: true))
        #expect(Self.problems(beta).isEmpty)
        #expect(beta.xcode?.path == "/Applications/Xcode-beta.app", "without the slash at its end")
        #expect(XcodeRequest().path == "/Applications/Xcode.app")
    }

    @Test func anotherTemplateTakesNoXcode() throws {
        let macOS = try #require(MachineTemplate.named(RestoreImage.catalogID))
        var request = MachineRequest(template: macOS, name: "mac")
        request.password = "secret"
        request.xcode = XcodeRequest(agreesToLicense: true)
        #expect(request.problems(template: macOS, host: Self.host).map(\.reason) == [.xcodeNotForTemplate])
    }

    @Test func anIPSWBeforeMacOS27IsRefused() {
        let older = RestoreImage(
            url: URL(filePath: "/tmp/UniversalMac_26.6.ipsw"), build: "25G5", version: "26.6", minimumCPUCount: 2,
            minimumMemorySize: 4 << 30)
        var request = Self.request()
        request.password = nil
        #expect(Self.problems(request, restoreImage: older).map(\.reason).contains(.xcodeNeedsSetUp))
    }

    // Its set-up needs unattended setup, which a Mac older than macOS 27 doesn't offer (ADR-0221).
    @Test func aMacBeforeMacOS27IsRefused() {
        var host = Self.host
        host.macOS = .floor
        let reasons = Self.request().problems(template: .macOSXcode, host: host).map(\.reason)
        #expect(reasons.contains(.needsMacOS(.macGuestProvisioning)))
        #expect(
            MachineRequestProblem(.xcode, .needsMacOS(.macGuestProvisioning)).description
                == "This Mac doesn't offer unattended macOS setup, which needs macOS 27 or later.")
    }

    @Test func theShareIsXcodesFolderReadOnlyWithoutEvents() {
        let share = XcodeSetUp.share(of: Self.xcode)
        #expect(
            share
                == SharedFolder(
                    name: "Xcode", folder: URL(filePath: "/Applications/Xcode.app"), readOnly: true, events: false))
        #expect(share.folder.path(percentEncoded: false) == "/Applications/Xcode.app")
        #expect((try? share.validate()) != nil)
    }

    @Test func theStepsCopySetUpDownloadAndKeepTheScreenOn() throws {
        let steps = try XcodeSetUp.steps(user: "ana", source: Self.source)
        let xcodebuild = "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"

        #expect(steps.first?.shown == .copyingXcode)
        #expect(
            Array(steps.first?.command.arguments.suffix(3) ?? []) == ["sh", Self.source, "/Applications/Xcode.app"])
        #expect(steps.first?.command.timeout == GuestCommand.maximumTimeout)
        #expect(steps.map(\.shown).filter { $0 == .copyingXcode }.count == 1)
        let commands = steps.map(\.command.arguments)
        #expect(commands.contains(["/usr/bin/xcode-select", "--switch", "/Applications/Xcode.app/Contents/Developer"]))
        #expect(commands.contains([xcodebuild, "-runFirstLaunch"]))
        #expect(commands.contains([xcodebuild, "-checkFirstLaunchStatus"]))
        #expect(commands.contains(["/usr/sbin/DevToolsSecurity", "-enable"]))
        let names = steps.map(\.name)
        #expect(
            try #require(names.firstIndex(of: "Xcode's first launch"))
                < #require(names.firstIndex(of: "Xcode's first launch check")))
        #expect(
            try #require(names.firstIndex(of: "xcode-select")) < #require(names.firstIndex(of: "Xcode's first launch")))
        let screen =
            try SandboxScreen.machineCommands(for: .macOS)
            + SandboxScreen.accountCommands(for: .macOS, user: "ana")
        #expect(screen.allSatisfy { command in steps.contains { $0.command == command } })
        let download = try #require(steps.first { $0.shown == .downloadingSimulator })
        #expect(Array(download.command.arguments.suffix(4)) == ["ana", xcodebuild, "-downloadPlatform", "iOS"])
        #expect(download.command.timeout == GuestCommand.maximumTimeout)
        #expect(
            steps.last.map { Array($0.command.arguments.suffix(5)) }
                == ["/usr/bin/xcrun", "simctl", "list", "devices", "available"])
        #expect(steps.allSatisfy { $0.command.user == nil && !$0.command.runsOnDesktop }, "root runs each, as asuser")
        #expect(steps.allSatisfy { !$0.name.isEmpty && $0.command.timeout <= GuestCommand.maximumTimeout })
    }

    // The account and the paths go in as arguments, so no name changes what a script runs.
    @Test func noScriptHoldsTheAccountOrAPath() throws {
        let steps = try XcodeSetUp.steps(user: "ana", source: Self.source)
        for step in steps where step.command.arguments.first == "/bin/sh" {
            let script = step.command.arguments[2]
            #expect(!script.contains("ana") && !script.contains(Self.source), "\(step.name)")
        }
        #expect(throws: (any Error).self) { try XcodeSetUp.steps(user: "a$(reboot)", source: Self.source) }
        #expect(throws: (any Error).self) { try XcodeSetUp.steps(user: "root;", source: Self.source) }
    }

    @Test func theNewStepsAndPhaseCodeAsTheirNames() throws {
        for step in [CreationStep.copyingXcode, .settingUpXcode, .downloadingSimulator] {
            let data = try JSONEncoder().encode(step)
            #expect(try JSONDecoder().decode(CreationStep.self, from: data) == step)
            #expect(String(decoding: data, as: UTF8.self).contains(step.encodedCase.rawValue))
        }
        #expect(CreationPhase.xcode.hasWorker)
        #expect(CreationStep.downloadingSimulator.description == "Downloading the iOS Simulator")
    }

    @Test func anAgentCannotMakeIt() {
        let job = JobRequest.createMachine(Self.request())
        #expect(throws: AgentOperationError.personOnly("Making a template")) {
            try AgentOperation.classify(job, by: "agent", media: nil, diffs: "/diffs") { _ in
                throw AgentOperationError.personOnly("no machine")
            }
        }
    }
}

// The copy script runs as the guest runs it, on this Mac's own sh, ditto and cmp.
@Suite(.timeLimit(.minutes(1))) struct XcodeCopyScriptTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xcode-copy-\(UUID().uuidString)")

    func app(_ name: String, version: String, file: String = "tool") throws -> URL {
        let app = folder.appending(path: name, directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("<plist>\(version)</plist>".utf8).write(to: contents.appending(path: "version.plist"))
        try Data(file.utf8).write(to: contents.appending(path: "tool"))
        return app
    }

    func copy(_ source: URL, to target: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            "-c", XcodeSetUp.copyScript, "sh", source.path(percentEncoded: false),
            target.path(percentEncoded: false),
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func tool(of app: URL) throws -> String {
        try String(contentsOf: app.appending(path: "Contents/tool"), encoding: .utf8)
    }

    @Test func copiesTheAppWholeOnceAndAgainForAnotherVersion() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try app("Share", version: "27.1")
        let target = folder.appending(path: "Xcode.app", directoryHint: .isDirectory)

        #expect(try copy(source, to: target) == 0)
        #expect(try tool(of: target) == "tool")

        try Data("changed in the guest".utf8).write(to: target.appending(path: "Contents/tool"))
        #expect(try copy(source, to: target) == 0)
        #expect(try tool(of: target) == "changed in the guest", "the same version.plist is not copied again")

        _ = try app("Share", version: "27.2", file: "new")
        #expect(try copy(source, to: target) == 0)
        #expect(try tool(of: target) == "new")
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false) + ".partial"))
    }

    @Test func aCutCopyIsReplacedAndAShareWithoutXcodeFails() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try app("Share", version: "27.1")
        let target = folder.appending(path: "Xcode.app", directoryHint: .isDirectory)
        _ = try app("Xcode.app.partial", version: "27.1", file: "half")

        #expect(try copy(source, to: target) == 0)
        #expect(try tool(of: target) == "tool")

        let empty = folder.appending(path: "Empty", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(try copy(empty, to: target) == 1)
        #expect(try tool(of: target) == "tool", "nothing is removed")
    }
}

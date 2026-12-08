import Foundation
import OSMatesDomain
import Testing

// ADR-0179: macos-xcode made from this Mac's Xcode, then `osmates run` of the sample's UI test on Simulator in throwaway
// clones of it, once passing and once failing on purpose, each returning xcodebuild's status and its result bundle.
// OSMATES_XCODE_TEMPLATE=make makes the template from OSMATES_MACOS_IPSW (latest by default) and deletes it at the end;
// another value names a macos-xcode template the library has, which stays.
extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_XCODE_TEMPLATE") != nil,
            "Set OSMATES_XCODE_TEMPLATE to make or to a macos-xcode template's name."))
    struct XcodeTemplate {
        let environment = IntegrationEnvironment.current

        static let password = "osmates-test"
        static let sample = IntegrationEnvironment.repository.appending(
            path: "Packages/OSMatesIntegration/Tests/OSMatesIntegrationTests/Fixtures/XcodeSample",
            directoryHint: .isDirectory)

        // xcodebuild's status when a test failed.
        static let testsFailed: Int32 = 65

        func xcodeTemplate(in environment: IntegrationEnvironment) throws -> (MachineDetails, made: Bool) {
            let requested = try #require(IntegrationEnvironment.setting("OSMATES_XCODE_TEMPLATE"))
            let decoder = PublishedJSON.decoder()
            guard requested == "make" else {
                let found = try environment.listing().machines.compactMap(\.configuration).first {
                    $0.name == requested
                }
                return (try #require(found, "the library has no machine \(requested)"), false)
            }
            let ipsw = IntegrationEnvironment.setting("OSMATES_MACOS_IPSW") ?? "latest"
            let name = "it-xcode-\(UUID().uuidString.prefix(8).lowercased())"
            // Before the create, so a run cut short still names the creation to delete.
            print("vm create \(name) --image \(MachineTemplate.macOSXcodeID)")
            let started = ContinuousClock.now
            do {
                let made = try decoder.decode(
                    MachineDetails.self,
                    from: Data(
                        IntegrationEnvironment.run(
                            environment.cli,
                            ["vm", "create", name, "--image", MachineTemplate.macOSXcodeID]
                                + (ipsw == "latest" ? [] : ["--ipsw", ipsw])
                                + ["--password-stdin", "--agree-to-xcode-license", "--json"],
                            input: Self.password + "\n", timeout: .seconds(4 * 3600)
                        ).utf8))
                print("vm create --image macos-xcode took \(ContinuousClock.now - started).")
                return (made, true)
            } catch {
                environment.remove(name)
                throw error
            }
        }

        func run(_ template: String, _ arguments: [String], in environment: IntegrationEnvironment) throws
            -> IntegrationEnvironment.Finished
        {
            try IntegrationEnvironment.finished(
                environment.cli, ["run", template] + arguments, timeout: .seconds(3600))
        }

        @Test(.timeLimit(.minutes(360)))
        func runsTheSamplesUITestOnSimulatorInThrowawayClones() async throws {
            let environment = try #require(environment)
            let running = try environment.virtualMachines().filter { $0.state != .stopped }
            try #require(running.isEmpty, "\(running.map(\.name)) run, and the suite runs one guest at a time")
            let (template, made) = try xcodeTemplate(in: environment)
            defer {
                if made { environment.remove(template.name) }
            }
            #expect(template.isTemplate && template.operatingSystem == .macOS)
            #expect(template.source?.image == MachineTemplate.macOSXcodeID)
            let xcode = try #require(template.source?.xcode, "the template names no Xcode")
            print("\(template.name) has \(xcode.spoken) from \(xcode.path).")

            // The account signs in by itself: no --desktop, which would sign a clone in with the password.
            let console = try run(
                template.name,
                [
                    "--", "/bin/sh", "-c",
                    "for i in $(seq 180); do u=$(stat -f %Su /dev/console); "
                        + "[ \"$u\" != root ] && echo \"$u\" && exit 0; sleep 1; done; exit 1",
                ], in: environment)
            #expect(console.worked, "\(console.errors)")
            #expect(console.output.trimmingCharacters(in: .whitespacesAndNewlines) == template.account.user)

            let home = "/Users/\(template.account.user)"
            let output = FileManager.default.temporaryDirectory.appending(
                path: "xcode-template-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: output) }
            func test(_ bundle: String, environment variables: [String]) throws -> IntegrationEnvironment.Finished {
                let local = output.appending(path: bundle).path(percentEncoded: false)
                let ended = try run(
                    template.name,
                    [
                        "--desktop", "--copy-in", "\(Self.sample.path(percentEncoded: false)):\(home)/XcodeSample",
                        "--copy-out", "\(home)/\(bundle):\(local)",
                    ]
                        + variables.flatMap { ["--env", $0] }
                        + ["--", "/bin/sh", "\(home)/XcodeSample/test.sh", "\(home)/\(bundle)"], in: environment)
                print("osmates run of \(bundle) took \(ended.took), exit \(ended.status).")
                return ended
            }

            let passed = try test("passed.xcresult", environment: [])
            #expect(passed.status == 0, "\(passed.errors)")
            #expect(passed.errors.contains("Copied "), "the result bundle came back")
            #expect(
                FileManager.default.fileExists(
                    atPath: output.appending(path: "passed.xcresult/Info.plist").path(percentEncoded: false)))

            let failed = try test("failed.xcresult", environment: ["TEST_RUNNER_EXPECTED_STATUS=Tapped 2"])
            #expect(failed.status == Self.testsFailed, "\(failed.errors)")
            #expect(
                FileManager.default.fileExists(
                    atPath: output.appending(path: "failed.xcresult/Info.plist").path(percentEncoded: false)),
                "a failed run copies its bundle out too")

            let left = try environment.virtualMachines().filter {
                $0.name.hasPrefix("\(template.name.prefix(40))-run-")
            }
            #expect(left.isEmpty, "\(left.map(\.name)) stayed after their runs")
        }
    }
}

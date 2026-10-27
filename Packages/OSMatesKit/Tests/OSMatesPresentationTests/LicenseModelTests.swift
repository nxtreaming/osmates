import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > License over the use case with fakes (ADR-0095 point 7).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct LicenseModelTests {
    let store = FakeLicenseStore()
    let files = FakeLicenseFiles()

    func model(at now: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> LicenseModel {
        LicenseModel(
            licensing: Licensing(store: store, verifier: FakeLicenseVerifier()), read: files.read, now: { now })
    }

    func file(_ license: License) -> URL {
        files.add(FakeLicenseVerifier.token(for: license) + "\n")
    }

    @Test func installingAFileShowsItsLicense() async {
        let model = model()
        #expect(model.state == LicenseState())
        let license = FakeLicenseVerifier.license()

        await model.install(fileAt: file(license))

        #expect(model.lastChange == .installed(license))
        #expect(model.state == LicenseState(license: license, standing: .paid))
    }

    @Test func anEndedLicenseShowsAsEnded() async {
        let license = FakeLicenseVerifier.license()
        let model = model(at: license.expiresAt)

        await model.install(fileAt: file(license))

        #expect(model.state.standing == .ended)
        #expect(model.state.license == license)
    }

    @Test func aRefusedFileSetsTheReasonAndKeepsTheState() async {
        let license = FakeLicenseVerifier.license()
        let model = model()
        await model.install(fileAt: file(license))

        await model.install(fileAt: files.add("signed.elsewhere", named: "Other.osmateslicense"))
        #expect(model.lastChange == .refused(.badSignature))
        #expect(model.state.license == license)

        await model.install(
            fileAt: files.add(String(repeating: "a", count: 16 * 1024 + 1), named: "Big.osmateslicense"))
        #expect(model.lastChange == .refused(.tooLarge))

        await model.install(fileAt: URL(filePath: "/Licenses/Missing.osmateslicense"))
        guard case .refused(.unreadable) = model.lastChange else {
            Issue.record("A missing file was \(String(describing: model.lastChange))")
            return
        }
        #expect(model.state.license == license)
    }

    @Test func reloadSeesAFileTheCLIInstalled() {
        let model = model()
        let license = FakeLicenseVerifier.license()

        store.replace(with: FakeLicenseVerifier.token(for: license))
        #expect(model.state.license == nil)
        model.reload()

        #expect(model.state.license == license)
        #expect(model.lastChange == nil)
    }

    @Test func removeClearsTheState() async {
        let model = model()
        await model.install(fileAt: file(FakeLicenseVerifier.license()))

        model.remove()

        #expect(model.state == LicenseState())
        #expect(model.lastChange == nil)
        #expect(store.token() == nil)
    }

    @Test func aManagedLicenseRefusesChanges() async {
        let managed = FakeLicenseVerifier.license(licensee: "Managed Inc.")
        store.manage(FakeLicenseVerifier.token(for: managed))
        let model = model()
        #expect(model.state == LicenseState(license: managed, standing: .paid, isManaged: true))

        await model.install(fileAt: file(FakeLicenseVerifier.license()))
        #expect(model.lastChange == .refused(.managed))
        model.remove()
        #expect(model.lastChange == .refused(.managed))

        #expect(model.state.license == managed)
    }
}

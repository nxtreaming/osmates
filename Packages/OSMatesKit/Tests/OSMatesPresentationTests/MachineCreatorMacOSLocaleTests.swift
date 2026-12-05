import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// A macOS machine's form starts at this Mac's language, region, time zone and keyboard, which send nothing (ADR-0125).
extension MachineCreatorModelTests {
    func macOSModel() async throws -> MachineCreatorModel {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)),
            hostLocaleSource: FakeHostLocale())
        await model.load()
        try choose("macos", in: model)
        model.password = "s3cret-pass"
        model.passwordConfirmation = "s3cret-pass"
        return model
    }

    @Test func macOSStartsAtThisMacsLanguageAndRegion() async throws {
        let model = try await macOSModel()
        #expect(model.macLanguage == nil && model.macRegion == nil && model.macTimeZone == nil)
        #expect(model.macKeyboard == nil)
        #expect(model.hostLocale == FakeHostLocale.vietnam)
        #expect(model.macKeyboardChoices.map(\.id).contains("com.apple.keylayout.Dvorak"))
        #expect(model.macTimeZoneAreas.contains { $0.area == "Europe" && $0.zones.contains("Europe/London") })
        #expect(model.macRegionChoices.contains("GB"))
        #expect(model.macLanguageChoices.contains("en-GB"))
    }

    @Test func sendsNothingForThisMacsChoices() async throws {
        let model = try await macOSModel()
        #expect(model.request?.locale == nil)
        model.macRegion = "GB"
        model.macKeyboard = "com.apple.keylayout.Dvorak"
        #expect(model.request?.locale == LocaleChoices(region: "GB", keyboards: ["com.apple.keylayout.Dvorak"]))
        model.macKeyboard = "com.apple.keylayout.Klingon"
        #expect(
            model.problems(for: .keyboard) == [
                MachineRequestProblem(.keyboard, .unknownMacKeyboard("com.apple.keylayout.Klingon", .notInstalled))
            ])
        model.macKeyboard = nil
        model.macRegion = nil
        #expect(model.request?.locale == nil)
        try choose("debian-13", in: model)
        #expect(model.request?.locale == nil, "another system leaves them")
    }
}

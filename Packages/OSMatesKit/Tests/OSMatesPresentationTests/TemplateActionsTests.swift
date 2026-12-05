import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// A template makes machines, turns back into a machine and goes; nothing starts or changes it. A shut-down library
// machine that stays becomes one (ADR-0161).
@Suite struct TemplateActionsTests {
    typealias M = MachineScenario
    static let template = M(state: .stopped, isTemplate: true)

    @Test func aTemplateMakesMachinesTurnsBackAndGoes() throws {
        let condition = try #require(Self.template.libraryCondition)
        #expect(condition.origin == .template)
        let allowed = Set(MachineActions.available(condition).map(\.action))
        #expect(
            allowed == [
                .newFromTemplate, .removeTemplate, .showSnapshots, .delete, .showActivity, .showRecordings,
                .showInLibrary, .rename,
            ])
        let actions = MachineActions(condition)
        #expect(actions.refusal(of: .start) == .origin(.template))
        #expect(actions.refusal(of: .insertDisc) == .origin(.template))
        #expect(actions.refusal(of: .takeSnapshot) == .origin(.template) && actions.allows(.showSnapshots))
        #expect(actions.resolve(.template) == .removeTemplate)
    }

    @Test(arguments: [
        (M(state: .stopped), true), (M(state: .failed), true), (M(state: .running), false),
        (M(state: .suspended), false), (M(state: .stopped, origin: .library(isEphemeral: true)), false),
        (M(state: .stopped, isCompacting: true), false), (M(state: .stopped, isTemplate: true), false),
    ])
    func aShutDownMachineThatStaysBecomesATemplate(_ machine: M, _ becomes: Bool) throws {
        let actions = MachineActions(try #require(machine.libraryCondition))
        #expect(actions.allows(.makeTemplate) == becomes, "\(machine.testDescription)")
        #expect(!actions.allows(.newFromTemplate) || machine.isTemplate)
    }

    @Test func templatesHaveASectionOfTheirOwn() throws {
        let template = try #require(Self.template.entry)
        let machine = try #require(M(state: .stopped).entry)
        let sections = LibrarySections(entries: [machine, template])

        #expect(sections.machines.map(\.id) == [machine.id])
        #expect(sections.templates.map(\.id) == [template.id])
        #expect(sections.entries.map(\.id) == [machine.id, template.id])
    }
}

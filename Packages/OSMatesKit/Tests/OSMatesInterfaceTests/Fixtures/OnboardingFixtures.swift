import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@MainActor
enum OnboardingFixtures {
    // An earlier osmatesd that still runs a machine, one that is still starting, one on an engine this update changes,
    // and a job.
    @MainActor
    struct Update {
        enum Situation {
            case pending, replaced, needsApproval, readOnly, otherCopy
        }

        static let machine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running")
        static let starting = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000002", name: "fedora", kind: .machine, library: true,
            engineRevision: "e1", memory: 4 << 30, state: "running", refusal: "it is still starting")
        static let engine = UpdatePlan.Item(
            id: "A1B2C3D4-0000-4000-8000-000000000003", name: "windows-11", kind: .machine, library: true,
            engine: true, engineRevision: "e0", memory: 8 << 30, state: "running")
        static let job = UpdatePlan.Item(
            id: "job-0123456789ab", name: "vm exec debian", kind: .job, state: "running on debian")
        static let application = "/Applications/OSMates.app"

        let situation: Situation
        let app = FakeInstalledApp(own: .build(FakeInstalledApp.b))
        let agent = FakeLaunchAgentControl(registeredBuild: FakeInstalledApp.a.signature)
        let service: FakeUpdateService

        init(_ situation: Situation = .pending) {
            self.situation = situation
            let identity = ServiceIdentity(
                build: FakeInstalledApp.a,
                application: situation == .otherCopy ? "/Users/alex/Downloads/OSMates.app" : Self.application,
                processIdentifier: 512, phase: .outdated)
            service = FakeUpdateService(
                identity: identity,
                plan: UpdatePlan(
                    phase: .outdated, room: 100 << 30, items: [Self.machine, Self.starting, Self.engine, Self.job]))
        }

        func model() -> UpdateModel {
            let transition = UpdateTransition(
                service: service, app: app, agent: agent, loginJob: FakeLaunchAgentControl(),
                remoteHelper: FakeLaunchAgentControl(), lock: FakeBundleLock(),
                lockFile: URL(filePath: "/tmp/finish-update.lock"), processIdentifier: 300, isIdle: { true },
                timing: UpdateTransition.Timing(
                    poll: .milliseconds(10), registerRetry: (.milliseconds(10), .milliseconds(100)),
                    identityWait: .milliseconds(200), bringBackWait: .milliseconds(200)))
            return UpdateModel(transition: transition, installedVersion: "0.2.99", relaunch: {})
        }

        // The update ends in a situation the app reaches by itself.
        func reach(_ model: UpdateModel) async {
            switch situation {
            case .pending, .otherCopy:
                await model.check()
            case .replaced:
                app.replace(with: AppBuild(version: "0.3.0", signature: "dddd4444"))
                await model.check()
            case .readOnly:
                app.isOnReadOnlyVolume = true
                await model.check()
            case .needsApproval:
                agent.requireApproval()
                service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
                service.onDrain { plan in
                    var ready = plan
                    ready.phase = .ready
                    ready.items = []
                    return ready
                }
                await model.check()
                await model.finish()
            }
        }

        // The drain suspends the first machine until the test fails its step.
        func failTheDrain() {
            var failing = Self.machine
            failing.step = .failed
            failing.reason = "its memory could not be saved"
            service.set(
                plan: UpdatePlan(
                    phase: .draining, room: 100 << 30, items: [failing, Self.starting, Self.engine, Self.job]))
        }

        func sheet(_ model: UpdateModel) -> some View {
            prepareDrain()
            return FinishUpdatingView()
                .environment(model)
        }

        private func prepareDrain() {
            service.onDrain { plan in
                var draining = plan
                draining.phase = .draining
                draining.items[0].step = .suspending
                return draining
            }
        }

        func pending(_ model: UpdateModel) -> some View {
            LibraryShell(
                selection: .constant(nil), machineView: .constant(.overview),
                sections: LibrarySections(entries: LibraryFixtures.items().filter { $0.isInLibrary }),
                detail: .updatePending, search: .constant(""),
                unavailable: LibraryUnavailable(.off),
                destination: { _ in EmptyView() },
                updatePending: {
                    UpdatePendingView()
                        .environment(model)
                        .environment(
                            ServiceRegistration(
                                control: FakeLaunchAgentControl(status: .requiresApproval),
                                loginJob: FakeLaunchAgentControl(), remoteHelper: FakeLaunchAgentControl(),
                                isOnReadOnlyVolume: false, build: nil, openLoginItems: {}, whenRegistered: {}))
                })
        }
    }
}

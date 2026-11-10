#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesPlatform
    import Synchronization

    // UpdateSheetUITests' earlier osmatesd, served from the plan file the TestUpdatePlan default names; a drain writes
    // <file>.drain.json, so nothing outside the app changes.
    enum TestUpdatePlan {
        static let key = "TestUpdatePlan"

        static func transition(app: AppSignature) -> UpdateTransition? {
            guard let path = UserDefaults.standard.string(forKey: key),
                let data = try? Data(contentsOf: URL(filePath: path)),
                let plan = try? JSONDecoder().decode(UpdatePlan.self, from: data),
                let own = app.own.build
            else { return nil }
            let service = Service(
                file: URL(filePath: path), plan: plan, own: own, application: app.launchPath.path
            )
            return UpdateTransition(
                service: service, app: app, agent: Agent(service: service), loginJob: RegisteredAgent(),
                remoteHelper: RegisteredAgent(), lock: NoLock(), lockFile: URL(filePath: path + ".lock"),
                processIdentifier: getpid(), isIdle: { true })
        }

        final class Service: UpdateService {
            private let file: URL
            private let own: AppBuild
            private let application: String
            private let state: Mutex<(plan: UpdatePlan, current: Bool)>

            init(file: URL, plan: UpdatePlan, own: AppBuild, application: String) {
                self.file = file
                self.own = own
                self.application = application
                state = Mutex((plan, false))
            }

            func identity() async throws -> ServiceIdentity {
                let current = state.withLock { $0.current }
                let earlier = AppBuild(version: "0.0.1", signature: "0000aaaa", engine: own.engine)
                return ServiceIdentity(
                    build: current ? own : earlier, application: application, processIdentifier: 1,
                    phase: current ? .serving : state.withLock { $0.plan.phase })
            }

            func plan() async throws -> UpdatePlan {
                state.withLock { $0.current ? UpdatePlan(phase: .serving, room: 0, items: []) : $0.plan }
            }

            func drain(_ choices: [String: UpdateChoice], application: String, unattended: Bool) async throws
                -> UpdatePlan
            {
                let written = choices.mapValues(\.rawValue)
                try JSONEncoder().encode(written).write(to: URL(filePath: file.path + ".drain.json"))
                return state.withLock { state in
                    state.plan.phase = .ready
                    for index in state.plan.items.indices {
                        state.plan.items[index].holds = false
                        state.plan.items[index].step =
                            choices[state.plan.items[index].id] == .cancel ? .ended : .stopped
                    }
                    return state.plan
                }
            }

            func bringBackStatus() async throws -> [BringBack] { [] }

            func becomeCurrent() {
                state.withLock { $0.current = true }
            }
        }

        struct Agent: LaunchAgentControl {
            let service: Service

            var status: LaunchAgentStatus { .enabled }
            func register() throws { service.becomeCurrent() }
            func unregister() async throws {}
            var registeredBuild: String? { nil }
            func recordRegistration(by build: String) {}
        }

        // Registered already, so the check registers nothing outside the app.
        struct RegisteredAgent: LaunchAgentControl {
            var status: LaunchAgentStatus { .enabled }
            func register() throws {}
            func unregister() async throws {}
            var registeredBuild: String? { nil }
            func recordRegistration(by build: String) {}
        }

        struct NoLock: BundleLock {
            final class Lease: BundleLease {}

            func acquire(at file: URL, holder: WorkerLock) async throws -> any BundleLease { Lease() }
            func holder(at file: URL) async -> WorkerLock? { nil }
        }
    }
#endif

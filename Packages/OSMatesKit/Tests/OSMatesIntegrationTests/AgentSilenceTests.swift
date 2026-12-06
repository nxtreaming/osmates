import Darwin
import Foundation
import OSMatesDomain
import Testing

// Programs outlive a silent or restarted guest agent, and every wait on the guest ends with a reason
// (ADR-0071), on a Debian machine from the library.
extension IntegrationTests.AgentCore {
    func finished(_ arguments: [String], in environment: IntegrationEnvironment) throws
        -> IntegrationEnvironment.Finished
    {
        try IntegrationEnvironment.finished(environment.cli, arguments)
    }

    func detached(_ machine: String, _ arguments: [String], in environment: IntegrationEnvironment) throws -> String {
        let started = try IntegrationEnvironment.run(
            environment.cli, ["vm", "exec", "--detach", machine, "--"] + arguments)
        return try #require(started.split(separator: " ").first { $0.hasPrefix("job-") }.map { String($0.dropLast()) })
    }

    func job(_ id: String, in environment: IntegrationEnvironment) throws -> JobStatus {
        let decoder = PublishedJSON.decoder()
        return try decoder.decode(
            JobStatus.self, from: Data(environment.run(environment.cli, "job", "status", id, "--json").utf8))
    }

    // Counts to 90, a second at a time, and exits 7.
    static let counter = "for i in $(seq 1 90); do echo $i; sleep 1; done; exit 7"

    // Stops the agent for `seconds`, two seconds from now, from a program the agent started and does not wait for.
    static func stopsTheAgent(for seconds: Int) -> String {
        "sleep 2; p=$(systemctl show -p MainPID --value osmates-agent); kill -STOP $p; sleep \(seconds); kill -CONT $p"
    }

    static let ninety = (1...90).map(String.init).joined(separator: "\n") + "\n"

    // The previous code's job failed at about 20 s and its release killed the counter when the agent woke.
    @Test(.timeLimit(.minutes(10))) func aJobOutlivesASilentAgent() async throws {
        let environment = try #require(environment)
        let name = try machine("silence-job", in: environment)
        defer { environment.remove(name) }
        let mark = try environment.lastEvent(of: name)

        let counting = try detached(name, ["sh", "-c", Self.counter], in: environment)
        _ = try detached(name, ["sh", "-c", Self.stopsTheAgent(for: 45)], in: environment)
        let ended = try await environment.eventually(timeout: .seconds(240)) {
            try job(counting, in: environment).state.isFinal
        }

        let status = try job(counting, in: environment)
        #expect(ended && status.state == .succeeded, "\(String(describing: status.failure))")
        #expect(status.result == .process(GuestProcessState(isRunning: false, exitCode: 7)))
        #expect(try environment.run(environment.cli, "job", "output", counting) == Self.ninety)
        let lost = try #require(try environment.event("the guest agent stopped answering", of: name, after: mark))
        #expect(try environment.event("connected", of: name, after: lost) != nil)
    }

    @Test(.timeLimit(.minutes(10))) func execOutlivesASilentAgent() async throws {
        let environment = try #require(environment)
        let name = try machine("silence-exec", in: environment)
        defer { environment.remove(name) }

        _ = try detached(name, ["sh", "-c", Self.stopsTheAgent(for: 45)], in: environment)
        let counted = try finished(["vm", "exec", name, "--", "sh", "-c", Self.counter], in: environment)

        #expect(counted.status == 7, "\(counted.errors)")
        #expect(counted.output == Self.ninety)
        #expect(counted.errors.contains("guest agent does not answer"), "\(counted.errors)")
        #expect(counted.errors.contains("guest agent answers again"), "\(counted.errors)")
    }

    // An agent that restarts ends its programs with it in Linux; the job says so, and nothing runs twice. A restart
    // this quick records no event: the agent never went silent, and the same build connected again.
    // Virtualization.framework does not say when the guest restarts itself, so the reason names both; the engine does,
    // so its reason names the agent alone.
    @Test(.timeLimit(.minutes(10))) func aJobSaysTheAgentRestarted() async throws {
        let environment = try #require(environment)
        let name = try machine("silence-restart", in: environment)
        defer { environment.remove(name) }

        let sleeping = try detached(name, ["sleep", "300"], in: environment)
        let restarting = Date.now
        _ = try detached(name, ["sh", "-c", "sleep 2; systemctl restart osmates-agent"], in: environment)
        let ended = try await environment.eventually(timeout: .seconds(90)) {
            try job(sleeping, in: environment).state.isFinal
        }

        let status = try job(sleeping, in: environment)
        #expect(ended && status.state == .failed)
        // The restart's own 2 s, then the reason within 30 s.
        let took = status.updatedAt.timeIntervalSince(restarting)
        #expect(took < 32, "the job ended \(took) s after the restart was sent")
        let failure = status.failure?.description ?? ""
        let fate =
            try environment.stored(name).engine == .hypervisor
            ? "it restarted, and systemd ends its programs with it, sleep (PID" : "either of which ends sleep (PID"
        #expect(failure.contains("connected again") && failure.contains(fate), "\(failure)")
        #expect(try environment.exec(name, ["pgrep", "-f", "sleep 300"]).exitCode == 1, "nothing was left running")
    }

    // A guest whose agent never comes back: vm exec says why within its minute, with exit 125.
    @Test(.timeLimit(.minutes(10))) func execAnswersWhenNoAgentComes() async throws {
        let environment = try #require(environment)
        let name = try machine("silence-none", in: environment)
        defer { environment.remove(name) }

        // Not `mask`: the unit's file is in /etc/systemd/system, which systemctl will not mask.
        _ = try detached(name, ["sh", "-c", "sleep 2; systemctl --no-block stop osmates-agent"], in: environment)
        try await Task.sleep(for: .seconds(10))
        let answered = try finished(["vm", "exec", name, "--", "true"], in: environment)

        #expect(answered.status == 125)
        #expect(answered.took < .seconds(75), "\(answered.took)")
        #expect(answered.errors.contains("Nothing answered in the guest"), "\(answered.errors)")
        #expect(answered.errors.contains("The guest agent has not answered for"), "\(answered.errors)")
    }

    // Power loss: the worker ends on SIGTERM, the machine starts again, and vm exec answers within 2 minutes.
    @Test(.timeLimit(.minutes(10))) func execAnswersAfterAPowerCut() async throws {
        let environment = try #require(environment)
        let name = try machine("silence-cut", in: environment)
        defer { environment.remove(name) }
        let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)

        kill(worker, SIGTERM)
        #expect(try await environment.eventually(timeout: .seconds(60)) { kill(worker, 0) != 0 })
        let started = ContinuousClock.now
        try environment.run(environment.cli, "vm", "start", name)
        let answered = try finished(["vm", "exec", name, "--", "true"], in: environment)

        #expect(answered.status == 0 || answered.status == 125, "\(answered.errors)")
        #expect(ContinuousClock.now - started < .seconds(120))
        if answered.status != 0 {
            #expect(!answered.errors.isEmpty)
        }
        let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "worker")
        Attachment.record(log, named: "\(name)-worker.log")
    }
}

// osmatesd answers for a worker that does not, and input queued behind input waits for it (ADR-0071).
extension IntegrationTests.AgentCore {
    // Ubuntu: Debian's cloud kernel leaves the EFI stub's screen and has no USB keyboard or pointer.
    func displayMachine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
        let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "ubuntu-26.04", "--memory", "2G", "--display",
            "1280x800", "--user", "osmates")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        return name
    }

    // A worker held for 50 s: a screenshot, a click and exec each answer within their bound, the click's the longest,
    // naming the worker, and exec exits 125. Once the worker runs again, so do the calls.
    @Test(.timeLimit(.minutes(10))) func answersWhileTheWorkerIsHeld() async throws {
        let environment = try #require(environment)
        let name = try displayMachine("silence-held", in: environment)
        defer { environment.remove(name) }
        let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
        let image = environment.workDirectory.appending(path: "\(name).png")
        defer { try? FileManager.default.removeItem(at: image) }

        kill(worker, SIGSTOP)
        let resumes = Task {
            try await Task.sleep(for: .seconds(50))
            kill(worker, SIGCONT)
        }
        defer { kill(worker, SIGCONT) }
        let cli = environment.cli
        async let screenshot = Task.detached {
            try IntegrationEnvironment.finished(cli, ["vm", "screenshot", name, "--output", image.path])
        }.value
        async let click = Task.detached { try IntegrationEnvironment.finished(cli, ["vm", "click", name, "10", "10"]) }
            .value
        async let exec = Task.detached { try IntegrationEnvironment.finished(cli, ["vm", "exec", name, "--", "true"]) }
            .value
        let answers = try await [("the screenshot", screenshot), ("the click", click), ("exec", exec)]
        // The click's own bound and osmatesd's 10 s, then 10 s for the command on a busy host.
        let point = DisplayPoint(x: 10, y: 10)
        let longest =
            InputAction.answerBound([.click(at: point, button: .left, count: 1, modifiers: [])]) + .seconds(20)
        for (call, answer) in answers {
            #expect(!answer.worked && answer.took < longest, "\(call) took \(answer.took): \(answer.errors)")
            #expect(answer.errors.contains("The worker of \(name) did not answer"), "\(call): \(answer.errors)")
        }
        #expect(answers[2].1.status == 125)

        try await resumes.value
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try IntegrationEnvironment.finished(cli, ["vm", "exec", name, "--", "true"]).worked
            })
        #expect(try IntegrationEnvironment.finished(cli, ["vm", "screenshot", name, "--output", image.path]).worked)
        #expect(try IntegrationEnvironment.finished(cli, ["vm", "click", name, "10", "10"]).worked)
    }

    // A click sent a second into 2000 typed characters waits for them in the worker, and its bound counts theirs.
    @Test(.timeLimit(.minutes(10))) func aClickWaitsForTheTextAheadOfIt() async throws {
        let environment = try #require(environment)
        let name = try displayMachine("silence-queue", in: environment)
        defer { environment.remove(name) }
        let cli = environment.cli
        let text = String(repeating: "abcdefghij", count: 200)

        let typing = Task.detached {
            try IntegrationEnvironment.finished(cli, ["vm", "type", name, "--method", "keys", text])
        }
        try await Task.sleep(for: .seconds(1))
        let clicked = try finished(["vm", "click", name, "10", "10"], in: environment)
        let typed = try await typing.value

        #expect(typed.worked, "\(typed.errors)")
        #expect(clicked.worked, "\(clicked.errors)")
        #expect(!(typed.errors + clicked.errors).contains("did not answer"))
    }
}

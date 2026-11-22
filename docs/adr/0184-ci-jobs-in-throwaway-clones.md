---
status: proposed
date: 2026-11-12
---

# ADR-0184: CI jobs run in throwaway clones: GitHub's runner with a just-in-time configuration in each clone, and GitLab Runner's custom executor on `osmates runner gitlab`

- Builds on [ADR-0033](0033-clones-and-runs.md) and [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md)
  point 9 for throwaway clones, [ADR-0017](0017-macos-machines.md) and
  [ADR-0104](0104-shared-errors-and-recovery-actions.md) for the two macOS machines, [ADR-0160](0160-proxy-credentials.md)
  for credentials and [ADR-0164](0164-free-pro-and-team-editions.md) for the edition.

## Context

- A CI job should start on a clean machine and leave nothing behind. A Mac can run Linux and Windows on arm64 and
  macOS, two macOS machines at once.
- GitHub's REST API, version 2026-03-10 ([self-hosted runners](https://docs.github.com/en/rest/actions/self-hosted-runners)):
  - "Create configuration for a just-in-time runner": `POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig`,
    or `/orgs/{org}/...`, with `name`, `runner_group_id` and `labels` (1 to 100) required and `work_folder`. It answers
    201 with `runner` and `encoded_jit_config`, or 404, 409 and 422 with a `message`.
  - "Delete a self-hosted runner": `DELETE .../actions/runners/{runner_id}`, 204.
  - Headers: `Accept: application/vnd.github+json` and `X-GitHub-Api-Version`. A fine-grained token needs
    Administration (write) on the repository, or Self-hosted runners (write) on the organization
    ([permissions](https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens)).
    A classic token needs `repo`, or `admin:org`.
- GitHub's runner, [actions/runner](https://github.com/actions/runner) 2.338.2 of 2026-10-26, has releases for
  osx-arm64, linux-arm64 and win-arm64; GitHub calls arm64 Windows a public preview
  ([requirements](https://docs.github.com/en/actions/reference/runners/self-hosted-runners)).
  - With a just-in-time configuration it takes one job, and GitHub de-registers it after the job.
  - It reads each argument from `ACTIONS_RUNNER_INPUT_<name>` when the command line lacks it, masks it and removes the
    variable from its environment (`src/Runner.Listener/CommandSettings.cs`). GitHub's Actions Runner Controller
    starts its runners with `ACTIONS_RUNNER_INPUT_JITCONFIG` (`EnvVarRunnerJITConfig`).
  - GitHub assigns a job only to a runner that is online. A runner older than 63 days after a newer release gets no
    job; one that may update itself downloads the update first.
- GitLab Runner's [custom executor](https://docs.gitlab.com/runner/executors/custom/) (GitLab Runner 19.5):
  - `config_exec`, `prepare_exec`, `run_exec` and `cleanup_exec` are programs GitLab Runner starts for each job. Config
    prints JSON: `builds_dir`, `cache_dir`, `builds_dir_is_shared`, `hostname`, `driver`, `job_env` and `shell`.
    `job_env` reaches the later stages, not the job.
  - Each stage gets the job's CI/CD variables under `CUSTOM_ENV_`, and `BUILD_FAILURE_EXIT_CODE` (1),
    `SYSTEM_FAILURE_EXIT_CODE` (2) and `BUILD_EXIT_CODE_FILE` (`executors/custom/command/command.go`). Run gets a
    script's path and its stage's name. A system failure has GitLab Runner try some stages again.
  - A cancel or a timeout sends SIGTERM, then SIGKILL after `graceful_kill_timeout`. Cleanup runs after a failed
    stage too. Artifacts and caches need `gitlab-runner` on the job's `PATH`.
  - The page puts the executor in maintenance mode: critical security fixes, no new features.
- OSMates has throwaway runs whose clone the running osmatesd owns, so the next one deletes it (ADR-0033, ADR-0124
  point 9); ephemeral clones with a controlling process; one line for every start (ADR-0164 point 11); credentials whose
  values only osmatesd reads (ADR-0160); and one entitlement check (ADR-0164).

## Decision

1. **GitHub pools.** `CIRunnerPool` (`OSMatesDomain`) names a pool (1 to 30 lowercase letters, digits and hyphens),
   its source machine or template, 1 to 16 slots, the repository (`owner/repository`) or organization, the API
   (`https://api.github.com`, or a GitHub Enterprise Server's `https://<host>/api/v3`), the credential, labels, the
   runner group (1 by default), the runner's folder in the guest and whether the runner runs on the desktop.
   `CIRunnerPools` (`OSMatesApplication`), in osmatesd, keeps each pool's slots filled.
2. **A slot.** Each fill is a throwaway run of `DisposableRun`, named `<pool>-<8 hex>`, through
   `SupervisorCIRunnerMachines`:
   - it clones the source as a run clone and starts it with `queue`, then waits for its agent;
   - only then it registers the runner, named as the clone, with the labels `self-hosted`, the system (`Linux`,
     `macOS` or `Windows`), `ARM64` and the pool's own, records the registration and starts GitHub's runner with the
     configuration in `ACTIONS_RUNNER_INPUT_JITCONFIG`, never on a command line;
   - the runner is `run.sh` from `actions-runner` in the account's home on Linux and macOS, as the account, and
     `cmd.exe /c C:\actions-runner\run.cmd` on Windows, as LocalSystem unless the pool runs on the desktop
     ([ADR-0041](0041-programs-on-the-users-desktop.md));
   - once the runner exits, the clone is deleted, then the registration (a 404 is a runner GitHub removed already),
     and the slot fills again. A runner that exits with a failure, and any failure of the slot, waits 30 seconds,
     twice as long each time up to 5 minutes, until a run succeeds.
3. **Every path.** The clone goes whatever happens: the run deletes it after the program, after a failure and after a
   cancel. Removing a pool cancels its slots and returns once their clones and registrations are gone. A registration
   is requested in a task a cancel doesn't cut, so a runner GitHub made is always known. Registrations not yet removed
   are kept in `~/Library/Application Support/OSMates/Runners/runners.json` with the pools; osmatesd's next start
   removes them from GitHub before the slots fill, and one GitHub can't remove yet is tried again before each run of
   its pool. The record is read once, before a request or the start changes it, and a runner a slot holds is that
   slot's alone to remove. The clones of an osmatesd that ended are run clones, which the next one deletes.
4. **Two macOS places.** A pool of a macOS source has at most 2 slots. The slots of every pool share 2 macOS places
   (`CIRunnerPlaces`), handed on in the order slots asked, so a waiting slot has no clone and no runner. The start
   still queues in osmatesd's line for macOS machines that run outside the pools.
5. **The token.** The pool names a credential ([ADR-0160](0160-proxy-credentials.md)) with a header use for the API's
   host, such as `Authorization` after `Bearer `. osmatesd reads its value only to send it to that host, in that
   header, and never follows a redirect. No reply, log, record or trail entry carries it. The just-in-time
   configuration exists only in osmatesd's memory and the guest program's environment.
6. **GitLab.** `osmates runner gitlab config|prepare|run|cleanup` are the person's commands, which GitLab Runner calls:
   - config takes `--from <machine>` and `--shell`, names the clone `gitlab-<CI_RUNNER_ID>-<CI_JOB_ID>` from digits
     only, and prints the folders `builds` and `cache` in the account's home (`C:\builds` and `C:\cache` in Windows),
     `builds_dir_is_shared` false, the shell (bash, or `pwsh` in Windows) and the clone in `job_env`;
   - prepare checks the edition, deletes a clone of that name an earlier try left, clones the source as an ephemeral
     machine without shares, clipboard, sound or disc whose controlling process is its parent, GitLab Runner, and
     starts it with `queue` until its agent answers;
   - run feeds the script to the shell's standard input in the guest, as GitLab Runner's own executors do: `/bin/bash --login`,
     or `pwsh` and `powershell` with `-NoProfile -NoLogo -InputFormat text -OutputFormat text -NonInteractive
     -ExecutionPolicy Bypass -Command -`, as the account or LocalSystem in Windows, with its output streamed. A failed
     script exits `BUILD_FAILURE_EXIT_CODE` with its own status in `BUILD_EXIT_CODE_FILE`; a failure of the Mac or the
     guest exits `SYSTEM_FAILURE_EXIT_CODE`. SIGTERM kills the guest program and the stage ends by the signal;
   - cleanup stops and deletes the clone and prints what it did, whatever happened before;
   - a GitLab Runner that ends before cleanup ends the clone's controlling process, so osmatesd stops it, and as an
     ephemeral machine deletes it. osmatesd deletes a stopped ephemeral machine at its own start.
7. **Pro.** `EditionFeature.ciRunners`. Adding a pool and each GitLab prepare are `add`. Each slot's fill is `keep`:
   without the feature the slot waits, says why and asks again each minute, and nothing that runs stops. Listing,
   removing and cleanup need nothing.
8. **Command line.** `osmates runner list|add|remove` print `[CIRunnerPoolStatus]` and `CIRunnerPoolStatus` with
   `--json`, from `DaemonRequest.ciRunners`, `addCIRunner` and `removeCIRunner`, which only the app and the person
   send; the trail records an add and a remove with the pool's names and the credential's name. The `gitlab` stages
   speak GitLab Runner's protocol instead of `--json`, and exit with the statuses it gives (`gitLabRunner` in the API
   reference). MCP has no tool for runners: a pool sends the person's token.
9. **What the source needs.** For GitHub: the runner unpacked as GitHub's download steps put it, not configured. For
   GitLab: git, `gitlab-runner` on `PATH` for artifacts and caches, and PowerShell 7 in Windows unless `--shell
   powershell`.

## Consequences

- Each job waits for a clone to boot, unless a slot filled before it came. A source whose runner is behind GitHub's
  release downloads the update in every clone, so its runner is kept current.
- Removing a pool cancels the jobs under way in it; GitHub fails them.
- An osmatesd killed while GitHub registers a runner may leave an offline runner it never heard of; the person
  removes it in the repository's or organization's settings.
- The custom executor is in maintenance mode at GitLab: a later GitLab Runner that drops it needs another way in.
- A GitLab job's stage costs a command-line process and an XPC connection, as any `--json` caller's does
  ([ADR-0182](0182-outside-programs-drive-the-command-line.md)).

## Alternatives

- **A pool as a long-running `osmates` process.** The token would leave osmatesd, and the pool would end with its
  terminal.
- **`config.sh --ephemeral` in each clone.** It needs a registration token in the guest for an hour and a
  configuration step per clone; a just-in-time configuration is one request, and the runner can't outlive its job.
- **Actions Runner Controller and its scale sets.** They need Kubernetes.
- **GitLab's instance executor with a fleeting plugin.** It needs a plugin binary that speaks HashiCorp's go-plugin,
  and GitLab Runner reaching each guest over SSH or WinRM with keys of its own.
- **Speaking GitHub's or GitLab's runner protocols ourselves.** The vendors' runners do it, and keep up with it.

## Amendments

- Point 6 is amended on 2026-11-22: prepare's and cleanup's delete stop the clone, and osmatesd deletes an ephemeral
  clone once it stopped, so their own delete can be refused with `machineBeingDeleted`. They then read the library
  every half second and count the clone deleted once it is gone there, within the stop's bound of 200 seconds, as a
  trajectory run's delete does ([ADR-0203](0203-agent-trajectories-for-training.md)).

Tests: `CIRunnerPoolTests`, `CIRunnerPoolsTests`, `SupervisorCIRunnerMachinesTests`, `GitLabExecutorTests`,
`URLSessionGitHubRunnersTests`, `FileCIRunnerStoreTests`, `DaemonRequestAuditTests.recordsRunnerPoolsByTheirNames`,
`VirtualMachineSupervisorTests.aJobsDeleteOfACloneOsmatesdIsDeletingEndsOnceItIsGone`,
`VirtualMachineSupervisorTests.aJobsDeleteSaysWhenACloneOsmatesdIsDeletingStays`.

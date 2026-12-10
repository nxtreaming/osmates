---
status: accepted
date: 2026-12-08
---

# ADR-0244: A system tool's failure keeps its command, exit status and words, and a caller maps only what its rule recognizes

- Builds on [ADR-0104](0104-shared-errors-and-recovery-actions.md), whose point 12 says which failures make a handed
  file the wrong file.

## Context

- OSMates runs programs of the Mac and waits for them: `diskutil`, `hdiutil`, `ssh-keygen`, `git`, `xcode-select`,
  `log`, `socketfilterfw`, `tailscale`, Docker's credential helpers and the clients' own commands. Most go through
  `ChildProcess` (`OSMatesProcess`); Storage's `Tool.run` wraps it for `diskutil`, `hdiutil` and `ssh-keygen`.
- Each caller wrapped a failure in an error of its own. Several turned a failure they did not recognize into another
  error, or into nothing:
  - A Windows ISO that was fine failed with "it has no UDF volume" (#417): `diskutil image attach` on macOS 26 refused a
    mount point that did not exist yet, and the catch read every attach failure as the file's.
  - A Linux machine made from an ISO on another volume stopped at once, its window saying only that it was stopped: the
    disc's clone failed, and the start went on with the drive empty (ADR-0204).
  - Any failure to run `tailscale`, including a temporary file that could not be made, read as "Tailscale isn't
    installed", and any failure of `tailscale status` as "this Mac isn't connected to a tailnet".
  - A failure of `xcode-select -p` read as git not installed; a failure of `git rev-parse` other than "not a git
    repository" copied the folder without git; a firewall that could not be read left the network's explanation
    silent about it.
  - Where the words were kept, the command or the exit status was not: "The lookup ended with status 3.",
    "docker-credential-osxkeychain failed: …", "log show exited 1: …", and a program that did not start gave
    Foundation's sentence alone.

## Decision

1. **One failure.** `ToolFailure` (`OSMatesProcess`) is a program of the Mac that did not do what it was run for: its
   command as a shell takes it, so that it can be pasted into Terminal; how it ended (it could not start, it ran past
   its limit, it exited with a status other than 0, or a signal ended it); and what it said, standard error or, when
   that is empty, standard output, trimmed and cut to 2 KiB. A caller whose program may print a secret on standard
   output, as `tailscale cert` prints its key, keeps standard output out. Its text is
   "<command> exited with status 1: <words>", and its `localizedDescription` is the same, so a catch that keeps
   `localizedDescription` keeps the whole failure.
2. **Where it comes from.** `ChildProcess.run` throws one for a program that cannot start. `ChildProcess.succeeding`
   also throws one for a run that does not exit with 0 within its limit, and can name the command by its own words,
   as `git <arguments>` without the options OSMates adds. `Tool.run` and the ASIF conversion's runner throw one too.
   A cancel stays a cancel. `hdiutil makehybrid` runs without `-quiet`, which kept it from saying why it failed.
3. **The rule.** A caller maps a failure to its own error only when its rule recognizes the failure, by how it ended
   and by the tool's words. Any other failure leaves whole: as the `ToolFailure` itself, or as the text of the
   caller's failed case, which then holds the command, how it ended and the words. Nothing is turned into another
   case or into silence. An eject after a copy that worked is the one failure that fails nothing: it is logged, with
   its words.
4. **The places.** Every caller of `Tool.run` and `ChildProcess`, and the ASIF conversion, with its rule:

   | Place | Program | Recognized | Anything else |
   |---|---|---|---|
   | `MountedImage.copy` | `diskutil image attach` | an exit that says "failed to mount", "no mountable file system" or "not recognized", and a property list with no mounted volume: `WindowsMediaProblem.notUDF` | the `ToolFailure`; output that is no property list is a failure naming the command |
   | `MountedImage.copy` | `diskutil eject` | none | logged in the storage category; the copy stands |
   | `SeedImage.write` | `hdiutil makehybrid` | none | `StorageError.seedFailed` with the failure |
   | `FileMachineStore` staging, `writeAgentDisc` | `hdiutil makehybrid`, and `diskutil` for Windows media | the attach's rule above | `StorageError.writeFailed` with the failure |
   | `FileMachineStore.sshKey` | `ssh-keygen` | none | `StorageError.writeFailed` with the failure |
   | `RestoreImages.latest` | osmatesd `--latest-restore-image` | its own words with exit status 1: `restoreImageLookupFailed` with them | `restoreImageLookupFailed` with the failure |
   | `TailscaleCommand` | `tailscale` | no command where Tailscale installs it: `noTailscale`; `status` that says "Failed to connect to local Tailscale daemon": `notConnected` | `TailnetProblem.commandFailed`, `certificate` or `CloudProblem.funnel` with the failure; `cert` quotes no standard output |
   | `DockerCredentials` | `docker-credential-<name> get` | "credentials not found" on standard output: no login; past its limit: `helperTimedOut` | the `ToolFailure` |
   | `SystemGit.activeDeveloperFolder` | `xcode-select -p` | exit status 2, or "unable to get active developer directory" in either case (macOS 27 writes "Unable"): no developer folder, so `gitUnavailable` | `workspaceRefused` with the failure |
   | `SystemGit` | `git` | `rev-parse --is-inside-work-tree` with 128 and "not a git repository": no work tree; `rev-parse --verify -q HEAD` and `config --get` with 1: no commit, no value | `workspaceRefused` with the failure |
   | `SystemLog` | `log show` | past its limit: `timedOut`; "Must be admin" or "Must be root": `notAdministrator` | `SystemLogProblem.failed` with the failure |
   | `SystemLogAuditHeads` | `log show` | none | `AuditHeadsError.unreadable` with the failure |
   | `SystemHostNetwork.firewallState` | `socketfilterfw` | none | the failure as the firewall's one line, which names no state of the firewall |
   | `ClientRegistrar.runProcess` | a client's own command | none | `ClientError.commandFailed`, named by its first three words, with what it said as the program's words |
   | `HostAgentPrograms` | the agent's program of a batch | its exit is the result, whatever it is | the `ToolFailure` of a program that cannot start |
   | `ASIFImage.convert` | `diskutil image create from` | none | `ImageError.unpackerFailed` with the failure |

5. **Tests.** Each place has a unit test of what its rule recognizes and of a failure it does not, which keeps the
   command, the exit status and the words. A test puts a script in the tool's place: `FileMachineStore` runs
   `hdiutil`, `diskutil` and `ssh-keygen` from its `tools`, and `MountedImage.copy` and the ASIF conversion take
   `diskutil` as an argument. #417 is `MountedImageTests.aMountPointDiskutilRefusesIsItsFailureNotTheFiles`; the
   machine stopped with no reason is `aDiscTheStartNeedsWithoutACloneFailsTheStart` and
   `aDiscTheStartNeedsThatDoesNotOpenFailsTheStart` (ADR-0204).

## Consequences

- A failure shows the command a person can run again in Terminal, how it ended and what the tool said.
- A repository git refuses, as one with a broken configuration or one of another user that git calls dubious, is
  refused with git's words instead of being copied without git.
- A Tailscale that cannot be run for another reason than its absence says why instead of "isn't installed".
- A network explanation names a firewall that could not be read, and how.
- Texts are longer: a command with its paths and arguments.
- `tar` in `HostFiles` and VS Code's `code` start through their own spawns and keep their own wording; commands in a
  guest have results of their own; OSMates' own child processes report typed errors.

## Alternatives

- A typed error per tool: each would repeat the command, the status and the words, and a new tool would start without.
- Logging what is not recognized and keeping the caller's own error: the person reads the wrong cause, as with #417.
- The whole standard output and error in the failure: tools can print megabytes, and an error's text is bounded
  (ADR-0102).
- Standard output beside standard error: the tools here say why on standard error, and those that say it on standard
  output, as `diskutil` at times and Docker's credential helpers, leave standard error empty.

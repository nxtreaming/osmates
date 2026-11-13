---
status: proposed
date: 2026-11-10
---

# ADR-0163: `osmates code` opens a coding agent in a lasting Linux machine that holds a folder as its workspace, and snapshots it at each open

## Context

- A coding agent's harness, such as Claude Code or Codex CLI, runs programs, edits files and reaches the network with
  the rights of whoever starts it. Claude Code's own sandbox covers its shell, not its file tools, MCP servers or
  hooks, and Anthropic says to skip its permission prompts only in an isolated environment whose contents can be lost.
- What OSMates has:
  - the template for agents, a small Debian without a desktop that runs and clones without a source take, made by
    the first job that needs it ([ADR-0162](0162-template-for-agents.md));
  - workspaces: one per machine, a copy of a Mac folder in the guest that comes back as a git patch with a report of
    the return path, never a share ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md) points 5 to 10). A
    revert to a snapshot the machine had at the push forgets the workspace;
  - the agent sandbox preset: an ephemeral clone, no shares, the clipboard off, and a network that is never open: an
    open source's clone gets an allowlist of `preset:packages`, `preset:github` and `preset:models` (ADR-0082 point 12,
    amended on 2026-11-09). osmatesd refuses to open its clipboard, shares or network, whoever asks;
  - snapshots with origins, and retention that keeps the policy's Keep of each automatic origin and never the newest
    ([ADR-0079](0079-snapshots-and-machine-settings.md));
  - `osmates ssh` with OSMates' own ssh configuration, the machine's key and the guest's pinned host keys
    ([ADR-0056](0056-ssh.md)).
- A sandbox is deleted at its stop. Work on a project over days needs a machine that stays, keeps the harness and
  its sign-in, and can be put back when a session goes wrong, inside the copy or outside it.
- Claude Code installs with its installer from `claude.ai` and `downloads.claude.ai`, from apt, dnf or apk
  repositories on `downloads.claude.ai`, or with npm as `@anthropic-ai/claude-code` from `registry.npmjs.org`. The npm
  package installs the same native binary through a per-platform optional dependency, asks for Node.js 22 and warns
  (`EBADENGINE`) but works on an older one, and should not be installed with sudo, so that it can update itself. It
  reaches `api.anthropic.com` with an API key, and `claude.ai` and `platform.claude.com` for a subscription's sign-in.
  It asks for 4 GB of memory.
- Codex CLI installs with its installer from `chatgpt.com`, from GitHub's releases, or with npm as `@openai/codex`. It
  reaches `api.openai.com` with an API key, and `auth.openai.com` and `chatgpt.com` for ChatGPT's sign-in, which on a
  remote machine takes a device code.
- Debian 13's archive has Node.js 20, npm and git. `deb.debian.org` and `registry.npmjs.org` are in
  `preset:packages`; the vendors' installer hosts are in no preset.
- Credentials that stay on the Mac while a guest uses them, through a proxy, are not built.

## Decision

1. **The command.** `osmates code <folder> [--agent claude|codex] [--vm <machine>] [-- <harness arguments>]` opens a
   session, and `osmates code --undo [<folder>] [--vm <machine>]` undoes the latest. The domain plans an open from the
   library as it is (`CodeMachine`, `CodeOpening`) and the command line takes each step through osmatesd's own
   requests and jobs, as any of the person's commands; the steps are the ones those requests already check. The only
   new request is the session's snapshot (point 6). An open again after a failed one plans from what is there.
2. **Which machine.** `--vm` names a library machine by name or identifier, or the name of a new one. Without it, the
   machine is the lasting Linux library machine whose workspace is the folder, as `VirtualMachineCommand.Copy.absolute`
   resolves it: not a template, not temporary and not owned by a process. Two such machines are refused, naming them;
   none makes one named `<folder>-code`, numbered past the names machines and creations hold. An open refuses a
   machine that is not Linux, a template, a temporary machine, one a process owns, one that holds another folder's
   workspace, one from a spec file, and one that is paused or stopping.
3. **A new machine.** A clone job of the template for agents, which makes the template first when there is none
   (ADR-0162 point 4): lasting, no shares, the clipboard off, muted, and the agent sandbox's network as
   `MachinePreset.agentSandbox.egress(from:)` gives it from the template's policy, or from a creation's, which is open,
   when there is no template yet. The clone's first start is from its disk, so its filter has the allowlist from the
   first frame ([ADR-0086](0086-worker-enforces-network-egress-policy.md) decision 1). It is not the preset itself:
   the preset's clone is deleted at its stop, and its refusals keep an agent's sandbox closed; this machine is the
   person's, who may allow more with `vm egress`. Before its first start it gets the library's Linux defaults where it
   has less, 4 vCPUs, 4 GiB of memory and a 32 GiB disk through the `grow-disk` job: Claude Code asks 4 GB, and a
   project's builds need room. Nothing is lowered.
4. **Each open, in order.** A stopped, suspended or failed machine starts without a window and is waited for until its
   agent answers; a running or starting one is waited for until it does. A machine without a workspace gets the folder
   as one (`workspace push`, ADR-0082 point 5), at the account's home and the folder's name; one with it keeps its
   copy, so the guest's work carries over and the diff stays against the first push. The harness is installed when it
   is missing (point 5), then the session's snapshot is taken (point 6), then the terminal opens (point 8). An open
   that made the machine and fails before the folder is in, as when the push refuses the folder, deletes the machine,
   which holds nothing yet, so that the next open makes one again rather than a second one.
5. **The harness.** As root, Debian's `nodejs`, `npm` and `git` when one of `node`, `npm` and `git` is missing,
   waiting up to 5 minutes for apt's lock, which the guest's daily apt run can hold after a boot; as the
   machine's account, `npm config set prefix ~/.local` and `npm install --global <package>` when
   `~/.local/bin/<command>` is missing; then its `--version`. npm, because its registry is in the allowlist and the
   installers' hosts are not. The account's own prefix needs no sudo and lets the harness update itself. A script that
   fails fails the open with what it printed. `--agent` picks the harness; without it, the last session's, from the
   newest session snapshot's origin, else Claude Code.
6. **The session's snapshot.** A new origin `codeSession(agent, at)`, named "Before Claude Code, <time>", taken by
   osmatesd for the person-only request `snapshotCodeSession`, after the workspace and the harness, so that an undo
   keeps both. It is automatic: retention keeps the policy's Keep of them and never the newest, a kept one stays, and
   the person's snapshots are never pushed out. It saves memory when the machine's policy says so, of a running
   machine or from a suspended one's. The trail records it as its request, as a person's snapshot. `AgentGate` refuses
   it with `notPermitted`.
7. **Undo.** `--undo` reverts the machine `--vm` names, or the one that holds the folder, to its newest
   `codeSession` snapshot with the ordinary revert (ADR-0079): the machine is saved first as its policy says, a running
   one is turned off and boots the snapshot's disk again, or resumes its memory. Everything since the open goes: the
   copy's changes, files in `/tmp` and the home folder, packages, a sign-in made during the session. The workspace
   stays, since the snapshot came after the push and is not among the snapshots its record keeps. It refuses a folder
   no machine holds, a machine that does not exist, and a machine without a session snapshot.
8. **The terminal.** `osmates ssh`'s endpoint and ssh configuration (ADR-0056), with `-t` and the remote command
   `exec "$SHELL" -l -c '<PATH with ~/.local/bin>; cd <guest path> && exec <harness> <arguments>'`, every word quoted
   for the shell. The account's login shell reads its `~/.profile`, where the person keeps an API key. ssh runs as a
   child of the command, which ignores Control-C and Control-\ while it runs, as system(3) does. ssh starts with
   every signal at its default and none blocked, whatever the spawning thread blocks, and with only standard input,
   output and error; once it ends, the command says how to take the diff and that the machine still runs, and exits
   with ssh's status. The machine keeps running, so the next open needs no boot.
9. **What the command says.** Before the terminal: the harness, the machine, the copy and its guest path, whether the
   machine was made, the snapshot and the undo command; the network: the agent sandbox's allowlist with what each
   preset covers, open, blocked, or an allowlist of so many rules; the hosts a subscription's sign-in needs and the
   `vm egress --allow` command that adds them, unless they are in; that the harness keeps the API key or sign-in
   inside the machine, where anything there can read it, and that OSMates can't keep it on the Mac yet; and the Mac
   folders the machine shares, if any. The diff is `osmates workspace diff`'s, with its report of the return path
   (ADR-0082 points 8 to 10); the command does not take it.
10. **Output.** `--json` opens no terminal: it prints `CodeSession` (the machine, whether it was made, the harness,
    the folder, the guest path, the snapshot, the network, the shares, and `terminal`, the arguments `osmates ssh
    <machine> --` takes). `--undo --json` prints the revert's `RevertResult`. The command's statuses are the common
    ones and ssh's.

## Consequences

- The first open of a Mac with nothing cached downloads Debian's image, sets the template up, clones it, grows the
  disk, boots it and installs Node.js, npm, git and the harness: minutes. An open of a running machine takes the
  snapshot, a pause of a fraction of a second, and two short programs in the guest; a stopped one adds a boot.
- The machine keeps 4 GiB of the Mac's memory until it is stopped.
- Each session snapshot keeps the blocks the machine changed since it; the policy's Keep bounds them.
- The Mac's changes to the folder after the push do not reach the machine, and the diff is against the push.
- With an API key, the allowlist is all the harness needs. A subscription's sign-in needs the hosts the command names.
  The harness's telemetry and its update checks outside npm fail, as other hosts outside the allowlist do.
- The key or token is in the machine: whatever the harness runs can read it and send it to any host the allowlist
  has. An undo of the session in which the person signed in removes the sign-in.
- An undo turns a running machine off without a shutdown, as any revert does: the session's terminal ends with it.
- A machine `--vm` names keeps its own network and shares, which the command states; such a machine's shares break
  "only the folder" and are the person's choice.
- Agents do not call `osmates code`; its machine is a library machine like any other for their tools and grants.

## Alternatives

- One machine for every folder: a machine holds one workspace, and an undo would take back the other folders'
  sessions too.
- The agent sandbox preset as it is: its clone is deleted at its stop. A preset that lasts would add a value to
  `vm_clone`'s `preset` for one command of the person's, with the sandbox's refusals on a machine the person may
  need to widen.
- A share of the folder: the guest would write the Mac's files, `.git` configuration and hooks among them, and nothing
  would report the return path (ADR-0082 context).
- The vendors' installers: their hosts are outside the allowlist, which would have to grow for every machine.
- Adding the sign-in hosts to every machine's allowlist: wider than the sandbox's, for a path an API key does not
  need; the command gives the one line that allows them.
- A job in osmatesd for the whole open: the terminal is the client's, and each step is already a request or a job
  with its own checks.
- `exec` of ssh, as `osmates ssh` does: the command could say nothing once the session ends.
- Taking the diff at the end of each session: the person chooses when, and every diff holds all changes since the
  push anyway.
- Memory in every session snapshot: 4 GiB of the Mac's disk per session, where the disk alone undoes the session and
  the policy can still ask for memory.
- Agent sessions' snapshots ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10): they belong to an
  MCP session and its lease.

## Amendments

- 2026-11-10, [ADR-0160](0160-proxy-credentials.md): points 4, 8, 9 and 10, and the consequence that the key is in
  the machine. Proxy credentials exist now, so the key can stay on the Mac. An open takes the person's credential whose
  variable is the harness's, `ANTHROPIC_API_KEY` or `OPENAI_API_KEY` compared without case as osmatesd compares
  variables: one granted on the machine first, an active grant before an ended one, else one that goes to the vendor's
  API in the header the harness writes: `x-api-key` on `api.anthropic.com`, `Authorization` after `Bearer ` on
  `api.openai.com`, the field's name without case. When the machine's network lets osmatesd grant it, the open grants
  it with the person's `grantCredential` request for the standard 24 hours, which each open renews with the same
  placeholder and the grant's own choice of clones, after the workspace and before the harness's install, whose
  program starts wait for the guest to trust the authority. An open never widens or shortens a grant the person made:
  an active grant for another time than the standard 24 hours, such as until the machine stops, stays as it is, with
  no grant and no network change, and the terminal takes its placeholder. For a credential that goes to the API, an
  allowlist that lacks the API's host gets that host first, through the ordinary `egress` change, and the open says
  so even when the grant then fails; no other host of the credential is added. The terminal's remote command
  exports the grant's placeholder under the harness's variable and `NODE_EXTRA_CA_CERTS`, after the login shell has
  read `~/.profile`, since an ssh session is no program osmatesd starts; neither value is secret. `CodeSession` gains
  `credential`, the credential with its grant on the machine. Without such a credential the open grants nothing, says
  the key or sign-in stays in the machine, and gives the `osmates credential add` line that makes one. A credential the
  open can't grant leaves the same fallback, with the reason and its fix: another variable, another host or place, a
  blocked network, Open on Virtualization.framework, or another host of the credential that the allowlist lacks. A
  listing or grant osmatesd refuses does the same with its words. A subscription's sign-in is no credential, and its
  `vm egress --allow` line stays. With a credential, the key is in no file, environment or process of the machine;
  anything there can still use it against the vendor's API through the placeholder while the grant lasts. An undo
  keeps the grant, which the machine's configuration holds, and the authority, which the snapshot holds.
- Points 4 and 9 and the consequence that an API key needs only the allowlist are amended on 2026-11-13. Claude
  Code's first-run setup checks `api.anthropic.com` and `platform.claude.com` and exits when either fails, with an API
  key too ("Unable to connect to Anthropic services"), and the sandbox's allowlist lacks the second. `CodingAgent`
  has `startHosts`, `platform.claude.com` for Claude Code and none for Codex CLI. An open adds those an allowlist
  lacks, through the ordinary `egress` change, after the workspace and before the grant, whose plan sees the
  allowlist with them, and says so in its `Allowed ... in <machine>'s network access.` line. Open and blocked
  networks are left as they are. The subscription's line then names only the sign-in hosts still missing, `claude.ai`
  for Claude Code.

Tests: `CodeMachineTests.anOpenAllowsWhatTheHarnessReachesAtItsStart`, `CodeMachineTests`, `CodeCommandLineTests`, `SupervisorCredentialTests`,
`VirtualMachineSupervisorTests.aCodingSessionsSnapshotsAreKeptByThePolicysKeep`,
`VirtualMachineSupervisorTests.aCodingSessionsSnapshotSavesMemoryOfARunningMachineAsThePolicySays`,
`VirtualMachineSupervisorTests.aTemplateTakesNoCodingSessionsSnapshot`,
`PeerRoleTests.onlyThePersonsCommandLineSnapshotsACodingSession`, `DaemonRequestAuditTests`, `GuideTests`.

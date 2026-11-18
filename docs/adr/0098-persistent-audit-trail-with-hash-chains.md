---
status: accepted
date: 2026-10-28
---

# ADR-0098: osmatesd alone writes an audit trail with a hash chain, which outlives machines and names a changed line

- Builds on [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for who an agent is and how its client is
  found, and [ADR-0060](0060-stops-wait-for-windows-servicing.md) for `TerminationSignal`.

## Context

- Nothing on the Mac records who did what to a machine. Events are kept in memory, the last 2,000, and a restart of
  `osmatesd` loses them ([ADR-0035](0035-frames-events-and-input.md)). `vm delete` and a throwaway run's end take the
  bundle away, with its configuration and snapshots.
- Every request of every program passes `DaemonListener`'s router, which knows the caller: the app, the command line,
  a machine's window (the worker) or an agent's session, whose client `osmatesd` names by its signature
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)). An agent that runs `osmates` in its shell is the
  person to OSMates. `osmatesd` sees requests, not MCP tool calls: `vm_exec` becomes a job and its waits.
- What the platform gives a process of the person's user:
  - `chflags(2)`: the user who owns the file may set `UF_APPEND` (only appends) and `UF_IMMUTABLE` (no change); only root sets the
    `SF_` flags. On macOS 27 a file with `UF_APPEND` takes appends and refuses truncation, a rewrite, a rename, a link
    and `rm`; one with `UF_IMMUTABLE` also refuses appends. That user can clear either.
  - `fcntl(2)`: `F_BARRIERFSYNC` keeps writes in order on APFS; `F_FULLFSYNC` makes them permanent. On the development
    Mac, while another machine ran, a 317-byte append took 96 ms with `F_BARRIERFSYNC` and 119 ms with `F_FULLFSYNC`
    (1,000 each): too slow for every line.
  - The unified log's store, `/private/var/db/diagnostics`, is root's and readable by administrators; `log erase`
    needs root. `log show --style ndjson` gives each entry's process image path, process id and user id, and its
    predicate takes `processImagePath`. `OSLogStore.local()` would also need an entitlement Apple does not publish.
    On the development Mac a 30-day query took 10.5 s, and `osmatesd`'s oldest entry was about 2.5 days old.
  - Time Machine backs up `~/Library/Application Support` and leaves out `~/Library/Logs`.
- macOS's own audit (`audit_control(5)`) rotates its trail by size, expires files by age or total size, and by
  default goes on when it cannot write.
- RFC 8785 makes JSON canonical for hashing: keys in UTF-16 order, ECMAScript numbers, no normalization, an error on a
  lone surrogate. That matters when JSON is decoded and encoded again. A trail's lines never are.
- A hash of a short text, or of a known template with one secret in it, is as good as the text to anyone who can
  guess it.
- The hash chain and `osmates audit` belong to the audit trail, while the egress log keeps the
  least data on disk.

## Decision

1. **One trail.** `osmatesd` keeps one audit trail for the person's user in
   `~/Library/Application Support/OSMates/Audit`, beside the library and outside every bundle, so a machine's records
   outlive it. It is JSON Lines: UTF-8, one record a line, `\n` after each. Only `osmatesd` opens it for writing. The
   app, the command line, the MCP server and the workers never write it; the person reads it through `osmatesd`.

2. **What it records.** Each record has a `type`:
   - `call`, before `osmatesd` acts on a request, and `result`, after, with `ref` naming the call:
     - every request of an agent's session that names a machine or makes machines, reads included: information, the
       screen, logs, the snapshot list, guest files, the guest's clipboard and controls, programs, input, copies,
       snapshots, lifecycle, forwards, leases; with the refusals and questions `AgentGate` answers with;
     - the first request of each MCP call of an agent's session, whatever it asks, so every tool call that reaches
       `osmatesd` has a line;
     - every change the app, the command line or a machine's window asks for: start, stop, suspend, pause, resume,
       delete, clone, snapshots, settings, shares, forwards, the clipboard setting, a password set, ssh's key and
       stream, input, programs, copies, workspaces, grants, the person's answers, Take Control, Resume, End Session,
       Undo; and the app's drain before an update;
     - any request refused because its caller may not send it, whoever sent it;
     - not: the person's reads; any program's reads and waits of events, jobs, approvals, the display's state and the
       guest agent's readiness; listings that name no machine; a worker's own check-in, reports and records; the
       input, output and waits of a guest program after its start, beyond an agent call's first request.
   - `job`: a job's end, with `ref` to the call that started it.
   - `session`: an agent's session opened (its client's key, kind, name, organization, signer, executable, reported
     name, profile and the `osmates mcp` process) and its connection's end; and, for a command line's connection, its
     process and the client `osmatesd` found above it.
   - `event`: a machine's state changes, creation (with its origin, ephemeral or not, and its creator), deletion, a
     creation started or interrupted, restarts, resumes from memory, a discarded suspension, a Windows stop code, a
     guest kernel's fault, lease changes, the person taking control, a kept clone nobody sees, a workspace pushed,
     diffed, kept or forgotten, the guest's network addresses as it reported them; and what `osmatesd` does by itself:
     automatic snapshots, a session's snapshot, the snapshot before a revert or a new version, and retention's
     deletions.
   - `file`, `gap` and `prune`: points 5, 7 and 8.

3. **What a record holds.** `seq`, a number for the whole trail; `time`, RFC 3339 in UTC with milliseconds; `type`;
   `by`; `machine`, its identifier, its name or both, as the request or the event named it; `tool`; `op`; `detail`;
   `outcome`; `ref`; `job`; `prev`; `hash`.
   - `by` is `app`, `window`, `osmatesd`, `cli` with its session (`<pid>@<start>`) and the client found above it, none
     for a command typed in Terminal, which is part of macOS, or `agent` with the session and the client's name, kind
     and organization from its signature. A `cli` process that is gone, or is not OSMates' signed command, has no start
     time to read: its session is the pid alone.
   - `outcome` is `ok`, `refused` (with the operation and reason), `asked` (with the question), `failed` (with the
     error's case and, when the request carries no secret, at most 200 characters of its text, escaped) or
     `cancelled`.
   - Never: a password, a program's arguments or the values of its environment, a program's input or output, text
     typed or pasted, what a clipboard holds, the content of a file or a user-data. Instead:
     - a program: its path or name, how many arguments, the names of its environment variables, its account, folder,
       desktop and architecture;
     - input: how many actions of each kind, and characters typed or pasted;
     - a file copied between the Mac and the guest, and a screenshot: bytes and SHA-256; a guest file's digest an
       agent asks for: its size only;
     - a user-data, a chunk of a file written or read through the guest's file tools, a clipboard part, a program's
       input and a job's output: bytes only;
     - a request that carries a secret (programs, creations, clipboard copies, input, a password, signing in, guest
       file writes and clipboard): its error's case only; a job: its kind, state, structured result and output
       bytes, never its summary or progress.
   - A string the guest or a client wrote is escaped as `GuestText.escaped` does, control and bidi characters
     included, and cut at 1,024 bytes; a list keeps 64 entries and says how many more. A line is at most 16 KiB; past
     that its `detail` becomes `{"truncated": <bytes>}`.

4. **Line and chain.** `osmatesd` encodes a record with `JSONEncoder`, sorted keys and slashes unescaped, without
   `hash`. Its `hash` is the lowercase hex SHA-256 of those bytes, and the line is them with the closing `}` replaced
   by `,"hash":"<hex>"}`. `prev` is the hash of the record before, across files; the trail's first record has 64
   zeros. A verifier hashes a line's bytes as they are, without its last 75 (`,"hash":"`, 64 digits, `"}`) and with a
   `}`: nothing is decoded and encoded again, so no canonical form is needed. A record's hash covers its `prev` and
   `seq`.

5. **Files.**
   - Named by their first `seq` and the time they began, in UTC: `000000018213-2026-10-28T07-03-12Z.jsonl`, and read
     in `seq` order, so a clock set back changes nothing. `osmatesd` begins one when it starts, when the day changes
     in UTC and when the file passes 64 MiB. Its first record, `file`, names the file before, its last record's `seq`
     and hash, which are this one's `prev`, what `osmatesd` found at the end of it (complete, an incomplete last line,
     the line its check fails at, moved, bytes it did not write, or a record whose `seq` is 2^63 - 1 or more, which
     no record can follow and which it passes over), the build, version, process id and the person's account.
   - The folder is 0700, a file 0600, made with `O_CREAT | O_EXCL | O_NOFOLLOW` and written with `O_APPEND`, one
     `write(2)` a line, so a crash of `osmatesd` loses no line it wrote. `F_BARRIERFSYNC` follows from the store's own
     queue at most once a second while lines were written, and no write waits for it. It keeps the writes in order and
     says nothing of how far they reached the drive, so a Mac that loses power keeps the lines in order up to some
     point, at worst with an incomplete last line. The file being written has `UF_APPEND`. A file ends with
     `F_FULLFSYNC` and `UF_IMMUTABLE`. A file left with `UF_APPEND`, as after a crash, gets `UF_IMMUTABLE` at the next
     start, which begins a new file and never appends to it. A file `osmatesd` made but could not begin is removed.
   - One `osmatesd` writes at a time: it holds `flock(2)` on `Audit/lock` while it runs, and one that starts while
     another is still going away tries again every half second.
   - Before each line, `osmatesd` checks that its file is still at its path and has the size it wrote. A file moved,
     removed or changed by another process ends there, and the next file's `file` record says so.

6. **Who writes, who reads.** The router writes `call` before it hands a request on and `result` after it replies;
   `session` when an agent's session opens and its connection ends, and at a command line's first recorded request.
   `JobQueue` writes a job's end with the call it kept from the job's start. The supervisor's events and its own
   snapshots reach the trail through one ordered stream. `AuditTrail`, an actor in `osmatesd`, alone numbers, chains
   and writes them, behind `AuditStore`. `AuditReader` serves the reading requests beside it: it takes the current
   file's length and the head from `AuditTrail` in one call and reads the rest by itself, so reading or verifying
   never holds a request.

7. **When it cannot write.** The trail closes only when `osmatesd` exits: at `SIGTERM`, at the restart a client of
   another build asks for, and at the exit of an outdated `osmatesd` once the update is ready. An agent's request
   waits up to 5 seconds for the trail to open; one whose `call` still cannot be written, such as on a full volume, is
   refused with `auditUnavailable` before `osmatesd` acts on it: no agent works unrecorded. The person's requests go
   on. Their records wait in memory while the trail opens, at most 1,000; records that cannot be written are counted,
   and the next record that writes is preceded by a `gap` with how many, when and why. A next file that cannot begin
   fails the trail the same way; 5 seconds after a failure the next record opens it again.

8. **Retention.** A file goes 90 days after its last record. While the trail holds more than 1 GiB, the oldest files
   whose last record is older than 14 days go too, so a flood of records never pushes out the last 14 days. A `prune`
   record naming the file, its first and last `seq`, its last hash, the trail's size and the reason comes before
   each removal. A file without a record, such as one a crash left empty, ages from its last change. `osmatesd` runs
   retention at each new file, and it never stops the trail: a file it cannot remove stays, a second `prune` record
   with a `failed` outcome says why, and that `osmatesd` does not try again. Nothing else deletes or changes the trail:
   no request does, for anyone.

9. **Heads outside the files.** A head is a record's `seq`, hash and file.
   - `osmatesd` keeps its head in memory while it runs.
   - It logs the head to the unified log, subsystem `com.osmates.OSMates`, category `audit`, at notice level: at each
     new file, when an agent's session ends, at most once a minute while records come, after 1,000 records, and when
     the trail closes. The store's queue first makes the head's line permanent with `F_FULLFSYNC`, so no logged head
     names a line a power cut can take.
   - `verify` reads them back with `/usr/bin/log show --style ndjson` and a predicate on that subsystem, that
     category and a process image path ending in `/Contents/Helpers/osmatesd`, and keeps the entries of the person's
     user id whose image path ends so, within 120 seconds. It asks up to the second after its snapshot of the trail
     and compares the heads logged up to the snapshot: a head logged after it names records it did not read. When
     retention removed a file while it read, it reads again from a new snapshot.
   - A grey area under [ADR-0002](0002-public-apis-only.md): `man log` calls ndjson "JSON dictionaries" and documents
     none of the keys `verify` reads, `timestamp`, `processImagePath`, `processID`, `userID` and `eventMessage`. The
     canary is `SystemLogAuditHeadsTests.readsAHeadItPublished`, for an administrator, with the
     `parsesLogShowNdjson` fixture. The fallback is a `verify` without the log's heads: when every entry `log show`
     prints lacks the keys, leaving out its `{"count":…,"finished":1}` trailer, `verify` says so, as when the log
     cannot be read.
   - Time Machine keeps copies of the folder.

10. **Reading.** `auditRecords`, `auditMachines` and `verifyAudit` are the app's and the command line's. The command
    line has:
    - `osmates audit show [<machine>] [--session <id>] [--since <date>] [--json]`: a line a record, or the trail's own
      lines with `--json`. A machine is named by its name or identifier, also once deleted: the records that name
      it either way, every identifier a record gave that name and every name a record gave that identifier, and the
      results and job ends of its calls.
    - `osmates audit machines [--json]`: every machine in the trail, with its identifier, origin, whether it was
      ephemeral, its creator, when it was created and deleted.
    - `osmates audit verify [--against <file or folder>]... [--json]`.
    The app shows the trail in the agent activity view. No MCP tool or resource reads the trail, and `osmatesd`
    refuses the requests
    from an agent's session.

11. **Verify.** `osmatesd` reads every file in `seq` order and checks each line's hash, `seq` and `prev`, each file's
    `file` record against the file before, and `prune` records for the files retention removed. It compares the end
    of the trail with its own head, and every head in the unified log, whatever the trail says, with the record of
    the same `seq`. With `--against`, the command line reads each file of a kept copy, checks the copy's own chain,
    and compares each of its lines with the trail's line of the same `seq`. Each problem names the file and the line:
    - changed: the line does not hash to its `hash`;
    - rewritten: its hash is right, but the next line records another for it;
    - missing: `seq` skips, so records were deleted before this line, or after the last one, as the next file, a head
      or a copy shows;
    - pruned too early: a head or a copy's record less than 14 days old that the trail says retention removed;
    - a head from an `osmatesd` whose process id no `file` record names;
    - repeated or moved, incomplete, a file missing, a file that does not belong to the chain, a head that does not
      match, a line that differs from the kept copy or that the trail lacks.

    It prints the files and records checked, each problem, the gaps and prunes, and the heads with what they were
    compared with. It exits 0 when no problem was found and 1 otherwise. When the unified log cannot be read, or its
    entries lack the keys it reads, it says why and checks without it. Seqs come from the files, so `verify` compares
    them and never adds to one past the larger: a forged `seq` of 2^64 - 1 is a problem it names.

    ```
    Checked 6 files, records 1 to 18212, 2026-08-01T00:00:01.000Z to 2026-10-28T07:03:12.345Z.
    000000009043-2026-10-27T09-12-40Z.jsonl line 57: The line was changed: it does not hash to its hash.
    000000009043-2026-10-27T09-12-40Z.jsonl line 58: Record 9100 is missing before it; lines were deleted.
    Retention removed records 1 to 4210 (000000000001-2026-08-01T00-00-01Z.jsonl) at 2026-10-01T03:00:00.000Z.
    Head: record 18212 (000000018204-2026-10-28T07-03-12Z.jsonl line 9); 42 of 42 heads matched, osmatesd's and 41
    from the system log.
    ```

    A kept copy may start at any file: the files before its first are not asked for.

12. **Reach.**
    - OSMates' own folders, `~/Library/Application Support/OSMates` and `~/Library/Caches/OSMates`, with the library,
      the image cache and the ssh configuration's folder wherever they are, are the library's protected folders: no
      share holds or is inside one, and a workspace's push refuses them.
    - An agent's paths on the Mac, of copies, a throwaway run's copies, a workspace and its diff, and the clipboard's
      files, refuse them before any question.
    - Such a path, a workspace's folder and a protected folder are compared on their volume, through
      `F_GETPATH_NOFIRMLINK` on the deepest folder that exists, as the engine's file server compares a share's: a
      firmlink makes `/System/Volumes/Data/Users` and `/Users` one folder.
    - No request writes, renames or deletes a file of the trail.

13. **Tool calls.** `osmates mcp` sets a task-local value with the tool's name, or the MCP method for resources and
    tasks, and the request's JSON-RPC id while it answers. The envelope carries it as `tool`, at most 64 characters
    each. `osmatesd` records it for an agent's session only, as what `osmates mcp` reported. A call that sends
    `osmatesd` nothing, such as `guide` or one refused for its arguments, has no record.

14. **Limits.** The guest reaches the Mac through the guest agent, shares, the clipboard and the network; none of
    them reaches the trail. An agent over MCP has no tool and no request for it, cannot copy into or out of OSMates'
    folders, and cannot act while the trail cannot record it. A process of the person's user can clear the flags,
    rewrite the files and compute the chain again: an agent's client allowed to run commands, `osmates` run from an
    agent's shell (whose client the trail names, but which OSMates treats as the person), or code that escaped a guest
    into the engine's worker, which runs the device emulation as the person's user without a sandbox. Root can also
    erase the unified log. The chain then shows a change only against something the rewrite did not reach:
    `osmatesd`'s head while it runs, the heads in the unified log and copies such as Time Machine's. Such a process
    cannot delete the log's heads without an administrator's password, but it can push them out of the log's
    size-bounded store by logging a lot, and kill `osmatesd` to drop its head: the log's heads cover only the store's
    recent window, and kept copies remain the check over a longer span. A process can log false heads, which `verify`
    shows as problems. Records older than 14 days can be removed in the name of retention while the trail is past
    1 GiB. OSMates keeps no key: one the same user can use protects nothing more.

## Consequences

- A machine's records outlive `vm delete` and a throwaway clone's own deletion; `osmates audit show <name>` finds
  them by the name or the identifier.
- `osmates audit verify` names the line a change or a deletion touched, the last line of a file included.
- Each recorded request waits for one `write(2)` before `osmatesd` acts and one after. An agent at one request a
  second writes about 20 MB in 8 hours.
- A full volume stops agents, as it pauses machines.
- An agent's tool call shows in the trail by its name and id, beside what `osmatesd` did for it. A command run from
  an agent's shell shows that agent as its client.
- The trail says which program ran, not with what arguments; the agent's own transcript, and session recordings, have
  the rest.
- What the person does in a machine's window, typing, pasting, dropping or dragging files, is the person's own and
  not recorded: `osmatesd` never sees it.
- The unified log keeps heads for days, as its store's size allows; an older change is found against a kept copy. A
  person who is not an administrator gets no check against it, and `verify` says so.
- Deleting OSMates' folder in Finder asks about locked files; `chflags -R nouchg,nouappnd` clears them.
- No share or agent copy reaches `~/Library/Application Support/OSMates` or `~/Library/Caches/OSMates`, Permissions.json
  among them.
- The egress log can use the same line, chain and verify; the credential proxy and session recording add their records through
  `AuditRecorder`.

## Measurements

On 2026-10-30, main `2bfb93d`, with this Mac's trail of 8,316 KB:

- `osmates audit show` of a deleted machine printed its 303 lines in 1.74 s.
- `osmates audit verify` exited 0 in 10.39 s.
- `log show` alone, from the trail's first record, took 15.17 s and returned 152 heads, the oldest from 2026-10-30
  16:25:50.

`verify` stays a request: it ends well within a minute. On 2026-11-01, main `64cf02b`, `IntegrationTests.Audit` passed
5 of 5 on a library Debian 13 machine, and the Windows suite's `file-copy`, `desktop-programs`, `desktop-run`, `paste`
and `audit` steps passed on a clone of the Windows base.

## Amendments

- Amends the table of [ADR-0004](0004-layered-architecture.md): the domain imports Foundation and Apple's pure frameworks Compression
  ([ADR-0090](0090-linux-machines-from-arm-disk-images.md)) and CryptoKit;
- Amends the envelope of [ADR-0007](0007-ipc-contracts-and-wire-format.md): a request carries its sender's process identifier under `process`
  and, inside an agent's MCP request, the tool or method and the request's id under `tool`;
- Amends point 1 of [ADR-0031](0031-long-operations-run-as-jobs.md): a job's end is recorded with the call that started it;
- Amends points 5 and 7 of [ADR-0033](0033-clones-and-runs.md): what an ephemeral machine and a throwaway run did stays in the trail
  after they are deleted;
- Amends point 7 of [ADR-0035](0035-frames-events-and-input.md) and its last consequence: lifecycle, lease, workspace and guest network
  events also go to the trail, which a restart of `osmatesd` keeps;
- Amends points 1 and 9 of [ADR-0036](0036-mcp-surface.md): no tool or resource reads the trail;
- Amends point 6 of [ADR-0043](0043-shared-folders.md): OSMates' own folders, `~/Library/Application Support/OSMates` and `~/Library/Caches/OSMates`, are protected besides
  the library, the image cache and the ssh configuration's folder;
- Amends points 1, 2 and 11 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): the trail's requests are the app's and the command line's;
  `osmatesd` finds a command line's client as it finds an agent's, for the trail only; an agent's paths on
  the Mac refuse OSMates' own folders before any question; reading the trail is never an agent's;
- Amends points 5 and 7 of [ADR-0093](0093-daemon-updates-restore-running-machines.md): the app's drain is recorded; an `osmatesd` closes the trail when it
  exits, and the next one waits for it.
- Records a grey area under [ADR-0002](0002-public-apis-only.md): the keys of `log show --style ndjson` (point 9).
- Points 2 and 6 are amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): `begin` returns the call's `seq` in its ticket, and
  the trail records a recording's opening, its close with its index's SHA-256 and its removal, each awaited as
  a session's record is.
- Point 9 is amended by [ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md): one runner of `log show`, `LogShow`, serves the trail's heads and
  diagnostics, which also read the keys `subsystem`, `category` and `messageType`.
- Point 2 is amended by [ADR-0099](0099-engine-uses-usb-audio.md): each settled state of a machine's microphone is a recorded event.
- Point 3 is amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): a job's end keeps its failure's case for every kind.
- The input and screenshot details are amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): a `perform` that names a frame keeps it,
  and a screenshot's frame is its frame id.
- Points 6 and 10 are amended by [ADR-0107](0107-agent-window-and-machine-access-settings.md): a page's cursor holds the byte its next read starts from, and
  the store lists its files by name without opening them; `auditRecords` pages newest first, stops forward pages
  at `until`, returns the trail's `end`, and waits up to 30 seconds after it for a record;
  `osmates audit show --newest-first [--limit n]`; the app shows the trail in the Agents window.
- Points 2, 3 and 14 are amended by [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): `by` may be `guest`, with the guest's account
  and no session; only granted snapshots, reverts and restarts of a guest are recorded, refused ones once a
  minute as a count, and a guest's call that cannot be written is refused as an agent's is.
- Point 4 is amended by [ADR-0130](0130-api-versioning-and-published-json-schemas.md): a record's bytes go through the JSON escaping of [ADR-0102](0102-guest-content-is-marked-and-bounded.md), U+2028
  and U+2029 included, before they are hashed; earlier lines verify as they are.
- Point 10 is amended by [ADR-0126](0126-optional-crash-reports-and-usage-statistics.md): the app also reads the trail to count a day's starts and failed starts,
  which leave the Mac only as counts once the person turns usage statistics on.
- Points 6 and 13 are amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md): an agent's session record opens with the session and closes
  when its process exits, whatever its connections do, with `transport` in its detail; `osmates agent` sets the
  tool call with its own `<pid>@<start>` as the call.
- Point 3 is amended on 2026-11-03 with point 4 of [ADR-0093](0093-daemon-updates-restore-running-machines.md): `by` may be `remote`, Remote's
  helper, with no session; every request it sends is refused with `remoteUnavailable` until it serves something, and
  one that decodes is recorded under point 2 (`PeerRoleTests.remoteRefusesEverythingUntilTheHelperShips`).
- Point 2 is amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) (2026-11-04): `egressBlocked`, coalesced as its event is, and `egressChanged`
  are recorded events.
- Points 2 and 3 are amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: `session` is `<pid>@<start>` or `remote:<id>`; a
  remote session's `session` records carry transport `http`, listener, address and era; `remote`
  sends its own requests, and a token's creation and revocation are recorded without its secret.
- Points 2 and 3 are amended by [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on 2026-11-04: the actor `device` names a paired Mac by its
  id, name and fingerprint; a pairing, an unpairing and each paired Mac's connection are recorded so, never
  with a code or a nonce; and a device session's `session` record names the Mac.
- The app's view is amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): the trail shows in the library's Activity, not an
  Agents window ([ADR-0107](0107-agent-window-and-machine-access-settings.md) point 7), and Verify Trail… is cut from the app; `osmates audit verify` keeps it.
- The cut above is undone on 2026-11-10 by [ADR-0155](0155-library-window-and-shared-engine.md) point 17's amendment: Activity's toolbar has Verify
  Trail…, which checks the whole trail whatever the filters show; a copy kept elsewhere stays `--against`'s.
- Point 2 is amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: the `credential` event, a grant made,
  renewed, revoked or ended, is recorded by the credential's name; a credential's add, change, remove, grant and revoke
  are recorded with its hosts, places and variable, never its value, and an add's or a change's failure keeps no text.
- Point 2 is amended by [ADR-0168](0168-writable-shares-report-return-paths.md) on 2026-11-10: an event may write
  several lines; a comparison of a machine's writable shares writes one `returnPathChanged` line a file, at most 256,
  then `returnPathsLeftOut` with the rest's count, and a share osmatesd cannot read is `returnPathsUnwatched`.
- Points 2 and 3 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a passkey at the tailnet name is a
  `device` actor, named by its id, name and fingerprint; `registerPasskey` records its name, site and fingerprint,
  never the link's code; a push subscription's add and removal record the passkey and the push service's host, never
  its keys; each sign-in is the passkey's `session` record, with the route `web`.
- Points 2 and 3 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a paired Mac's `openRemoteView` is its call, whose result names
  the view's id; the view's start and end are the Mac's `session` records with the route `/v1/view`, the view's id and
  the machine, the end with why it ended, `machineStopped` for each view a stop ends. A Sign In from the Mac is its
  `signIn` call, without its error's text.
- [ADR-0180](0180-app-intents-for-library-machines.md) (2026-11-11): the app's requests from its App Intents carry the
  origin `shortcuts`, which osmatesd takes from the app alone and records as the session of `by: app`; `audit show`
  prints `app (shortcuts)`.
- Points 6 and 10 are amended on 2026-11-12 by [ADR-0107](0107-agent-window-and-machine-access-settings.md) point 7's
  amendment of that day: `auditMachines` answers from an index of the trail's machines, file by file, instead of
  reading every line of every file, which took 5 to 12 seconds of a core on a trail of 200,434 records in 905 files.
  - A file's summary holds the machines its lines name: by identifier, with their names, count of records and their
    last `created` and `deleted` events by `seq`, and apart the lines that named only a name no earlier line of the
    file gave an identifier. Folded over the files in `seq` order, such a name takes the identifier the files before
    gave it, so the answer is what reading every line gives.
  - `AuditTrail` adds each record it writes, as the line holds it, to the file's summary. A file it ends as it wrote
    it never changes again: its summary is saved with the file's length and last hash in
    `~/Library/Caches/OSMates/AuditMachines/<file>.json`, 0600 in a 0700 folder (`AuditIndexStore`,
    `FileAuditIndexStore`). A file it ends because another process moved it or wrote to it is read as it is once
    asked. Retention's removal of a file removes its summary.
  - At the trail's open, saved summaries whose length and last hash still match their file are taken, and every other
    file, as after a first start, a crash or a cleared cache, is read once in the background at utility priority, one
    read at a time, which a request waits for. A reader without the writer's index reads each closed file once and
    the file being written up to its snapshot each time. While no file is live in the index, as before the trail
    opens while an older osmatesd still writes, the newest file is read as it is for each request and not kept.
- Points 2 and 3 are amended by [ADR-0194](0194-cloud-clients-through-tailscale-funnel.md) on 2026-11-12: a cloud
  client's session record says listener `funnel`, and its client is its grant; a cloud client's request to the Mac,
  the app's answer and a revocation are changes, recorded without a code, token or secret.
- Points 2 and 10 are amended by [ADR-0196](0196-audit-export-for-organizations.md) on 2026-11-13: `osmates audit
  export` writes a range of the trail's lines as stored between a header and an end that says what the chain check of
  the range found, and osmatesd exports it each day into a folder; each daily run is its `event` record
  `auditExported`, and a change of the schedule is a recorded change. `audit verify --against` reads exports too.
- Point 2 is amended by [ADR-0198](0198-usb-camera-on-the-engine.md) on 2026-11-13: settled camera states are recorded
  events, and `camera` and `cameraDevice` changes record what the person named.

Tests: `AuditLineTests`, `AuditChainTests`, `namesTheLargestSeqWithoutOverflow`, `AuditDetailTests`, `AuditRetentionTests`, `AuditToolCallTests`, `AuditActorTests`, `VirtualMachineEventTests.auditsLifecycleLeasesWorkspacesAndNetworkOnly`, `AuditTrailTests`, `goesOnWhenRetentionCannotRemoveAFile`, `failsAndOpensAgainWhenItCannotBeginTheNextFile`, `passesOverASeqNoRecordCanFollow`, `AuditReaderTests`, `AuditMachineIndexTests`, `AuditMachineIndexTests.beforeItsTrailOpensTheNewestFileIsReadForEachRequest`, `FileAuditIndexStoreTests`, `ActivityTableTimingTests.auditMachinesOverManyFilesAnswersFromTheIndex`, `recordsWhileAVerifyRuns`, `comparesOnlyHeadsLoggedUpToTheSnapshot`, `verifiesAgainWhenRetentionRemovedAFileMeanwhile`, `AgentGateTests.refusesAgentsPathsInOSMatesFolders`, `AgentGateTests.refusesAgentsPathsInOSMatesFoldersThroughTheDataVolume`, `HostFilesTests.namesAPathOnItsVolumeThroughFirmlinks`, `AgentAccessTests.identifiesACommandLineClientWithoutSavingIt`, `MachineLibraryTests.refusesAShareOfOSMatesOwnFolders`, `WorkspaceSyncTests.refusesThePushOfTheAuditFolder`, `JobQueueTests.recordsAJobsEndWithItsTicketAndOutputBytes`, `JobQueueTests.reportsAFilesSHA256`, `VirtualMachineSupervisorTests.recordsAuditedEventsAndItsOwnSnapshots`, `FileAuditStoreTests`, `SystemLogAuditHeadsTests`, `readsAHeadItPublished`, `callsEntriesWithoutItsKeysUnreadable`, `MessageEnvelopeTests.carriesTheToolCallAndTheProcess`, `MessageEnvelopeTests.sendsTheTaskLocalToolCallWithARequest`, `DaemonRequestAuditTests`, `DaemonListenerAuditTests`, `VirtualMachineToolboxTests.namesTheToolCallInItsRequests`, `ToolSchemaTests`, `WindowsSuitePlanTests`, `IntegrationTests.Audit`, `file-copy`, `desktop-run`, `paste`, `audit`.

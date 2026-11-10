---
status: proposed
date: 2026-11-10
---

# ADR-0168: osmatesd notes the files of writable shares that the Mac runs, and says what a machine changed

## Context

- A workspace comes back as a diff whose report lists the return path files: hooks, agents' and editors' settings,
  CI and build files ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 10). A writable share has no
  such step. Its guest writes the Mac's folder directly, the repository's real `.git` included, and the Mac's git
  and editor later run what it wrote. Nothing told the person.
- The host does not see who writes a share. Virtualization.framework serves virtio-fs inside its own process with no
  callback. The engine's file server sees requests, but a request does not say which guest program made it. FSEvents
  on the Mac reports the guest's writes and the person's own alike.
- ADR-0082 point 10's table matches paths of a diff, which never carries `.git`. Git runs hooks from `.git/hooks`
  or from `core.hooksPath`, relative to the folder the hooks run in, the work tree's top for a non-bare
  repository. It reads `.git/config`, `.git/config.worktree` with `extensions.worktreeConfig`, a submodule's
  `.git/modules/<name>/config` and its hooks there, and a `.git` file that names another git folder.
- Git's config.c parses a file in sections and keys ignoring case, `[section "sub"]` and the older `[section.sub]`
  as subsections, quotes, the escapes `\\`, `\"`, `\n`, `\t` and `\b`, a backslash before a line end, comments from
  `#` or `;` outside quotes, blanks outside quotes trimmed at a value's ends and each one space between words. It
  refuses a file with an unknown escape, an open quote or a broken header, and the last value of a key wins.
  `include.path` and `includeIf` read other files. `/usr/bin/git` without Xcode or the Command Line Tools asks the
  person to install them.
- `openat(2)` with `O_NOFOLLOW` of each name from its folder's descriptor follows no link on the way, also one
  swapped in meanwhile; `O_NONBLOCK` keeps the open of a FIFO from waiting. `readdir(3)` gives names in no order.
- macOS asks once for a process's access to Documents, Desktop, Downloads and removable volumes. `osmatesd` already
  reads such folders for copies and workspaces, and macOS asked for OSMates then. The worker opens a share's folder
  under its own identity ([ADR-0043](0043-shared-folders.md) point 7).
- An agent's session ends with its process ([ADR-0143](0143-agent-commands-share-mcp-sessions.md)). A share can hold
  a repository with a large `node_modules` or a monorepo of hundreds of thousands of files.

## Decision

1. **What is watched.** Every writable share of a machine a worker runs, a library machine or one from a spec file,
   on either engine. A read-only share is never read. A share added, or made writable, while the machine runs joins at
   once. One removed or made read-only stays until the next comparison, since the guest could write it until then.
2. **A share's return paths.** ADR-0082 point 10's table, with these rows, matched as that table is:

   | Group | Paths |
   |---|---|
   | hooks | `.git/hooks/**`, `.git/modules/**/hooks/**`, every file under a repository's `core.hooksPath` inside the share |
   | git | `.git`, `.git/config`, `.git/config.worktree`, `.git/modules/**/config`, `.git/modules/**/config.worktree` |

   - `core.hooksPath` is read from each repository's `.git/config` up to 1 MiB, as config.c parses it; a file git
     refuses sets none, and includes are not followed. A relative value is below the folder that holds `.git`; an
     absolute one counts below the share's folder only. Anywhere else, and with `~`, the change of `.git/config`
     that set it is what tells. A hooks folder a scan found stays one for the rest of the run, so a hook stays a hook
     when the guest points git elsewhere. A scan that finds one outside its repository's folder, where the walk may
     have passed it, walks the share again, twice at most.
   - A link is never followed. One whose path a row matches, or that stands where a row's folder is, as `.vscode` or
     `.git/hooks`, is a return path noted by its target. A link where any folder could be, as `src`, is not.
3. **What a file's mark is.** Its SHA-256 and whether it has an execute bit, which a hook needs. A file over 16 MiB,
   or any once the share's scan hashed 256 MiB, is marked by its size and modification time.
4. **When.** At a machine's `starting` state `osmatesd` reads its writable shares as the baseline. At a final state,
   stopped, failed, suspended or offline, it reads them again, compares, and drops the baseline. At the end of any
   agent's session it compares every running machine that has a writable share, and the scans become the baseline,
   so the next comparison tells only what came since. The host cannot tell which program wrote, so a session that
   never named a machine compares it too. A machine's steps run in the order of its events; a comparison that waits
   takes the session ends that come meanwhile.
5. **Off the path.** `ShareWatch` hears the supervisor's events as a sink
   ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md) point 2) and reads on a queue of its own. No start
   or stop waits for a scan, and a request waits only as point 10 says.
6. **Bounds.** A scan walks each folder's names in the order of their bytes, depth first. It lists at most 200,000
   files and folders, goes 64 folders deep, notes 10,000 return paths and passes over 64 folders it cannot list.
   Past a bound it stops and records the last path it reached. In a `.git` it walks only `hooks`, `modules` without
   `objects`, and a hooks folder. A comparison tells a file new only where the earlier scan saw its place, and gone
   only where the later one did: before where that scan stopped and outside a folder it could not list. A share whose
   folder cannot be read, or whose baseline stopped short, is told as `returnPathsUnwatched` with the reason.
7. **Reading.** Through the port `ShareFiles`. `HostShareFiles` opens the share's folder as the person named it,
   every name below it from its folder's descriptor with `O_NOFOLLOW`, and reads a file opened with `O_NONBLOCK`
   only when `fstat` says it is a regular file.
8. **What is told.**
   - The event `returnPathsChanged` carries the comparison: when (`stop` or `sessionEnd`), up to 256 changes, each with
     its share's name and folder, its path, `added`, `changed` or `removed`, its groups, and its mark after and
     before, and how many more. Paths and link targets are the guest's words
     ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)).
   - The trail records one `event` line a file, op `returnPathChanged`, and `returnPathsLeftOut` with the count past
     256. `returnPathsUnwatched` is recorded too. A mark is a digest, a size and a time, or a link's target, never a
     file's content ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point 3).
   - Each comparison that found a change is a notice, `paths-<osmatesd's start>-<sequence>`, in its machine's thread,
     an agent's machine's too: "<name> changed files this Mac can run", then up to three paths and how many more,
     escaped, and "Check them before git or an editor on this Mac runs them." Its category `share-return-paths` has
     Show in Finder, which, as a click does, selects up to 20 of the files, a removed one's folder. It always posts,
     as a banner, and is never withdrawn.
9. **Across a restart of `osmatesd`.** A baseline is kept in `~/Library/Application Support/OSMates/Shares/<id>.json`,
   which no share reaches (ADR-0098 point 12). The next `osmatesd` keeps a rejoining run's baseline, and compares one
   whose machine did not come back within the rejoin grace and 30 seconds, as at a stop.
10. **A writable share that holds a repository.** `MachineInfo.repositoryShares` names the writable shares whose folder,
    or one of its first 256 subfolders, holds a `.git`, as the scans and a read of the folder found it. A change that
    adds a writable share or makes one writable reads it again, up to 2 seconds before the answer. `vm set --share`
    then says: "Programs in <machine> can change files in <folder> that this Mac runs later, such as git hooks and
    editor tasks. Share a repository with --read-only, or copy it in with `osmates workspace push` instead." Machine
    Settings > Sharing shows the same under the share's row. Nothing refuses such a share.
11. **Where the code lives.** The domain has the rows, the sieve that spares most names the full match, the scan, the
    comparison, the report and the config reader. The application has `ShareScanner`, `ShareWatch`, the ports
    `ShareFiles`, `ShareWatchTarget` and `ShareWatchStore`, and `SupervisorShareWatchTarget`. `HostShareFiles` is in
    `OSMatesPlatform`, `FileShareWatchStore` in `OSMatesStorage`.

## Consequences

- The person learns which files a machine changed in a writable share before git or an editor on the Mac runs them,
  and the trail keeps a line for each, also after the machine is deleted.
- macOS asks once for OSMates' access to a shared folder in a protected place, at its first scan or at `vm set
  --share`. A scan waits for the answer; a denial makes the share unwatched, with the reason in the events.
- The baseline is read while the guest boots, before its agent mounts the shares on Linux and macOS. On Windows, a
  write in the first seconds of a start, before the scan reads that file, is not seen.
- A change made and undone between two comparisons is not seen. A file the guest writes while a scan reads it shows
  at the next comparison.
- A file the rules do not name, such as a script a Makefile runs, is not caught, as ADR-0082 says of diffs.
- `core.hooksPath` from an included file or the Mac's own git configuration is not read. A link to a folder outside
  the share, where no row's folder is, is not noted.
- `git init` in a guest's share shows the sample hooks as new.
- An agent's session end costs a scan of every running machine's writable shares, at most one waiting per machine.
- `osmatesd` keeps one baseline for each running machine, with at most 10,000 paths a share.

## Alternatives

- FSEvents on the Mac: it reports the person's edits and the guest's alike, coalesces, and can drop events.
- The engine's file server, which sees each write: Virtualization.framework's machines give no such hook, and a
  write does not name its program.
- Hashing every file of a share: seconds to minutes a start for a large repository, for files nothing runs.
- Refusing a writable share that holds a repository: shares serve builds and editors that need to write it; the
  person decides, with the warning.
- The Mac's git for `core.hooksPath`: it may ask the person to install the Command Line Tools, and it reads includes.
- Following links: they lead out of the share, to any file of the Mac.
- Comparing only at a stop: changes an agent leaves on a machine that keeps running would wait for its stop.
- Telling which session wrote a file: the host cannot know.

Tests: `ShareReturnPathsTests`, `ReturnPathTests`, `ShareWatchTests`, `HostShareFilesTests`, `FileShareWatchStoreTests`, `AuditTrailTests.writesARecordForEachReturnPathAShareChanged`, `NoticesTests.noticesTheReturnPathsAShareChanged`, `VirtualMachineSupervisorTests.watchesTheWritableSharesOfARun`, `MachineSettingsModelTests.warnsOfAWritableShareThatHoldsARepository`, `IntegrationTests.CloudImages.reportsTheReturnPathsAShareChanged`, `share-watch`.

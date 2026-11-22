---
status: proposed
date: 2026-10-26
---

# ADR-0082: Workspaces come out of a machine as a git diff, and Virtualization.framework machines get shares

## Context

Three things are needed: a folder of the Mac copied into a machine whose changes come back as a diff that knows
git, shares on the library's Linux and macOS machines, which run on Virtualization.framework, and change events from
the Mac in the guest, where a share has none.

What the platform gives:

- `VZVirtioFileSystemDevice.share` can be set on a machine's device, and a `VZMultipleDirectoryShare` serves several
  folders under one tag, each read-only or not. A tag is under 36 bytes. A device cannot be added to a running
  machine. A configuration with a virtio-fs device passes `validateSaveRestoreSupport()` on macOS 27; a save and
  restore with a share in use was never tried. Whether a mounted guest sees a replaced share without mounting it again
  is not documented.
- macOS guests mount the tag `com.apple.virtio-fs.automount` at `/Volumes/My Shared Files` by themselves; OSMates puts
  the agent's installer there ([ADR-0019](0019-macos-guest-agent.md)). Any other tag needs `mount_virtiofs` in the
  guest, and Linux mounts one with `mount -t virtiofs <tag> <folder>`.
- Linux's virtio-fs driver has a high-priority queue and request queues, no notification queue: a change the Mac
  makes reaches no inotify watch. It mounts with `default_permissions`, so the guest's kernel checks owners and modes,
  and a file the Mac user owns is not writable by a guest account of another user ID.
- `utimensat` that sets the modification time and omits the access time ends in `notify_change` with `ATTR_MTIME`
  alone, which fsnotify reports as `FS_MODIFY`, inotify's `IN_MODIFY`. Both times give `IN_ATTRIB`; omitting both
  returns before anything. A write of 0 bytes reports nothing. libuv reports `IN_MODIFY` and `IN_ATTRIB` as a change.
  FUSE asks the server for fresh attributes on `statx` with `AT_STATX_FORCE_SYNC`.
- `virtiofs.exe` sends `SETATTR` with `FATTR_MTIME` for a new last write time, in Windows' 100 ns units, and WinFsp
  reports a basic information change with a last write time as `FILE_ACTION_MODIFIED`.
- FSEvents reports changes per file (`kFSEventStreamCreateFlagFileEvents`), says when a folder must be scanned again
  (`kFSEventStreamEventFlagMustScanSubDirs`), and can leave out what the watching process did itself
  (`kFSEventStreamCreateFlagIgnoreSelf`). It does not say which other process made a change, and Virtualization's file
  I/O runs in a process of Apple's.
- Reports of Virtualization.framework shares show files the Mac changed staying stale in a guest, with `git diff`
  printing garbage until the share is mounted again.

What a diff that knows git must respect:

- A repository's own configuration can run programs. `git ls-files --others` runs the `core.fsmonitor` command, and
  so does each submodule's `ls-files`; `-c core.fsmonitor=false` stops it, in submodules too. A `.git` file can point
  at any repository of the Mac. Any folder a guest can write through a share can contain all of these.
- `copyfile(3)` with `COPYFILE_NOFOLLOW` leaves only the last name unfollowed. `openat` with `O_NOFOLLOW` of each name
  from its folder's descriptor follows no link on the way; `clonefileat` clones a link itself with `CLONE_NOFOLLOW`,
  and with `CLONE_NOFOLLOW_ANY` alone fails on one with `ELOOP`.
- A repository keeps credentials outside `.git/config` too: submodules' own configs under `.git/modules`,
  `config.worktree`, reflogs and `FETCH_HEAD` with remote URLs.
- `git apply` refuses a path with a `.git` component and a file beyond a symbolic link, applies a binary patch only
  with full blob names on its `index` line, and converts line endings and runs filters as the repository's
  attributes and the Mac's config say. A literal binary hunk is base85 of zlib data. Apple's `COMPRESSION_ZLIB` writes
  raw DEFLATE (RFC 1951), without zlib's header and Adler-32 (RFC 1950).
- What lands on the Mac can run there later: git hooks in the tree, agent settings that start MCP servers or hooks,
  CI workflows, build scripts, toolchain files, editor tasks and executables. These are the return path.
- `git` on a Mac is Xcode's or the Command Line Tools'; `/usr/bin/git` without either asks the person to install them.
- Git for Windows checks out links as files holding their target unless `core.symlinks` is on, and refuses a
  repository owned by another account.

The guest is untrusted. An agent in a throwaway clone that is deleted at its stop takes its work with it.

The defaults are: the agent sandbox preset comes now, with an ephemeral clone, no shares and the
clipboard off, and the preset will also get an egress allowlist and screen lock; the replay of the Mac's changes is on for every
writable share, and `--no-events` turns it off for one; macOS guests' mount and replay are included.

## Decision

1. **Shares on Virtualization.framework.** Every Linux and macOS machine on Virtualization.framework has a virtio-fs
   device tagged `osmates`, beside macOS's tools device, configured with an empty `VZMultipleDirectoryShare`, so a
   machine's configuration never depends on its shares. The worker sets the device's `share` to a
   `VZMultipleDirectoryShare` of the shares it serves, one folder per share by its name, read-only as the share says:
   before `start`, after `restoreMachineStateFrom` and before `resume`, and at each change. It checks each folder as the
   engine's file server does: open, its path on its volume (`F_GETPATH_NOFIRMLINK`), neither holding nor inside a
   protected folder or another share; the worker's composition root hands it that check. Validation no longer refuses
   shares on these machines, and the Settings window's Sharing pane offers them, as ADR-0079 point 8 has it for the
   engine's. This amends point 7 of ADR-0043, point 8 of ADR-0079 and, for these machines, point 4 of ADR-0013. The
   day 0 probe saves and restores a machine with shares served and files open in the guest. A save of memory that the
   framework refuses while the machine serves shares fails naming them, with the ways out: take the shares away, or take
   a snapshot without memory. If the probe finds that such saves always fail, the refusal comes before the save; if it
   fails with the empty device too, the device is added only at a cold boot of a machine that has shares, so a machine
   without shares stays suspendable, and the first share of a running machine waits for its next start. On Linux both
   saves worked, so neither applies there.
2. **The guest mounts them.** The agent mounts the tag as root: Linux at `/mnt/osmates` with `mount(2)`, type
   `virtiofs`; macOS at `/Volumes/osmates` with `mount_virtiofs`. The host asks with `share/mount {generation, names}`
   after the start, after a restore and after each change; `generation` is a 64-bit FNV-1a of the served shares' names,
   folders and read-only flags, and `names` are their names. The agent mounts again when it differs from the one it
   mounted with, which it keeps under `/run` (Linux) or `/var/run` (macOS). It never detaches the old mount: Linux
   gives a new mount of the device the old one's superblock while anything in the guest still uses it, with what it
   cached. So the unmount fails while something uses the mount point, on Linux as on macOS. A mount in use still lists
   a share set while the machine runs (the day 0 probe): when its root lists exactly `names`, the agent keeps it,
   records the new generation and answers mounted, not remounted; otherwise the mount fails, naming why. It answers
   `{root, mounted, remounted}`, and `guest/info` `sharesRoot` is the mount point. Windows answers with its drive and
   changes nothing. Until a mount covers a share, `vm info` and the Settings window's Sharing pane give it no path in
   the guest and name why, and a failed mount is an event. `osmates vm remount-shares <vm>` mounts again whatever the
   generation, for content the guest keeps stale, and fails while something uses the mount point. This amends point 9
   of ADR-0043.
3. **The guest account owns the Mac user's files.** A new Linux machine's account gets the Mac user's ID through
   cloud-init's `uid`, written as a YAML integer, so files the Mac user owns in a share are the account's in the
   guest. This amends point 7 of ADR-0015.
4. **The Mac's changes reach the guest's watchers.** For each writable share it serves, the worker watches the folder
   with FSEvents, file events, 100 ms latency; on the engine it ignores its own writes, which are the guest's. Per
   window of 100 ms it takes each changed path once and `lstat`s it on the Mac: an item there is replayed with its
   modification time, a path gone with its folder's. `share/replay {items: [{path, seconds, nanoseconds}]}` makes the
   agent read the item's time again from the server, without following a link, and set the modification time to that
   same value only when it equals the Mac's, so a replay never changes a time:
   - Linux reads with `statx` and `AT_STATX_FORCE_SYNC`, sets with `utimensat` and the access time `UTIME_OMIT`, and
     drops a regular file's cached pages with `posix_fadvise(POSIX_FADV_DONTNEED)`; inotify reports `IN_MODIFY`. A
     time older than the Mac's may be a replaced file's old node under the name, as after a save by rename: the agent
     reads the folder, whose `READDIRPLUS` gives the name its new node, and reads the time again.
   - Windows opens the item with `FILE_WRITE_ATTRIBUTES`, compares `GetFileInformationByHandle`'s time at 100 ns, and
     sets only the last write time; WinFsp reports `FILE_ACTION_MODIFIED`. The engine's file server leaves a time that
     equals the file's at 100 ns as it is, so the Mac's file keeps its nanoseconds. This amends point 5 of ADR-0043.
   - macOS reads through a new descriptor's `fstat` and sets with `utimensat`. When a guest still reads an older time
     than the Mac's, its agent answers `fresh: false`. One replaced file can read stale alone; after 3 batches in a
     row that replayed nothing and read stale, the worker stops the replay for that machine, which its events and `vm
     info` say. The day 0 probe checks what macOS's client shows, for a file written in place and one saved by
     rename.
   - The round trip gives the guest the file's attributes again. The agent refuses a path outside the shares' root.
   - Echo: the worker keeps each replayed path's modification time and size for 5 seconds, 65,536 paths at most, and
     drops an event whose `lstat` gives the same.
   - More than 2,048 paths in a window replay the folders that contain them, once each. A folder FSEvents says to scan
     again is replayed itself.
   - A read-only share gets no event: the guest refuses the time. On Linux its changed files' pages are still dropped.
   - A share's `events` is on by default; `vm set --share name=folder --no-events` turns it off for that share.
5. **Workspaces.** A machine has at most one workspace: a folder of the Mac copied into the guest, whose copy comes back
   as a diff. `osmates workspace push <vm> <folder> [--to <guest path>] [--replace]` copies it in a job. The guest path
   is by default the machine account's home and the folder's name (`/home/<user>`, `/Users/<user>`,
   `C:\Users\<user>`), and must not exist or be an empty folder. `--replace` forgets the workspace the machine had; its
   copy in the guest stays. A folder is refused when it, its git folder or its common git folder is, holds or is
   inside a writable share of any machine, or holds or is inside the machine library or the image cache. `vm info` and
   `vm_info` show the folder, the guest path, when it was pushed and the last diff. A revert to a snapshot the machine
   had when the copy went in, an agent session's undo among them, forgets the workspace and its baseline, and says so
   in an event; the record keeps those snapshots' identifiers, as their times have whole seconds. One push or diff of a
   machine runs at a time, as they share its bundle's `workspace/`; another is refused, and a stop's diff waits for
   the one under way.
6. **What goes in.**
   - A folder at the top of a git work tree: the files `git ls-files --cached --others --exclude-standard` lists, and
     submodules' tracked files with them. Every git command runs with `-c core.fsmonitor=false`,
     `--no-optional-locks` and `GIT_TERMINAL_PROMPT=0`, and reads only.
   - Its `.git` is built, never copied whole: `HEAD`, `index` with a split index's `sharedindex.*`, `packed-refs`,
     `shallow`, `refs/`, `reftable/`, `objects/` (cloned), `info/exclude` and `hooks/`, and a config OSMates writes.
     For a linked work tree, these come from the common git folder with the tree's own `HEAD` and `index`, once the
     common folder's `worktrees/` entry names this tree back. Each submodule's git folder under `modules/` is built
     the same way. A repository with `objects/info/alternates` goes in without history, and the job says why.
   - The config holds `core.repositoryformatversion`, `core.bare`, `core.logallrefupdates`, `core.worktree` for a
     submodule, `extensions.objectformat`, `extensions.refstorage`, `extensions.partialclone`, `remote.*.url` and
     `submodule.*.url`, `remote.*.fetch`, `remote.*.promisor`, `remote.*.partialclonefilter`, `submodule.*.active`,
     `branch.*.remote` and `branch.*.merge`, and per guest OS `core.filemode`, `core.symlinks`, `core.ignorecase` and
     `core.precomposeunicode` (Linux: true, true, false, false; macOS: true, true, true, true; Windows: false, false,
     true, false). An http(s) or ftp(s) URL loses its user information, where tokens go, any URL with a password loses
     it, and an ssh login name stays. Nothing else from the Mac's config goes in.
   - A folder inside a work tree but not at its top is refused, naming the top.
   - Any other folder: every file, link and folder in it.
   - Special files stay out, and the job lists them.
   - Git is the active developer folder's (`xcode-select -p`), never `/usr/bin/git`'s prompt. Without Xcode or the
     Command Line Tools a work tree is refused with `xcode-select --install`; another folder still goes in.
7. **The baseline.** Before anything is sent, each item is cloned into the bundle's `workspace/baseline/` through
   descriptors: every folder opened from the one before it with `O_NOFOLLOW`, a file with `fclonefileat`, or
   `fcopyfile` when the clone fails, a link with `clonefileat` and `CLONE_NOFOLLOW`, or `symlinkat` of its bytes on
   another volume. A name a link replaced on the way is refused; a listed file in a folder the person deleted is left
   out, as is a link whose target is not UTF-8. The `.git` items are reached the same way from their git folder's
   descriptor, a folder cloned whole or copied item by item on another volume. The guest gets the baseline, so the
   Mac's later edits change neither it nor the diff.
   `workspace/manifest.json` keeps the manifest (path, file or link, executable or not, size, SHA-256, a link's
   target), and the machine's configuration the record: the folder, the guest path, the commit at the push, the object
   format, the hooks path when it is inside the tree, the machine's snapshots then, what was left out, and the last
   diff. Linux and macOS unpack with
   tar as the machine's account. Windows unpacks with the agent's `archive extract`, links as files holding their
   target as Git for Windows does, every item owned by the account.
8. **What comes out.** `osmates workspace diff <vm> [--output <file>] [--json]` runs `osmates-agent workspace changes
   <guest path>` as root or LocalSystem, followed as ADR-0071 has it with 60 seconds for the agent, and sends it the
   manifest and the excludes file the tree's git reads (`core.excludesFile` from any scope, else git's default) on
   standard input; the diff fails when the program sends nothing for 60 seconds.
   The agent fails when the guest path is gone. It walks the copy without following links, leaves out `.git` and any
   folder holding a repository of its own, applies gitignore(5)'s rules (the copy's `.gitignore` files,
   `.git/info/exclude`, the Mac's excludes) to new paths only, as git's wildmatch does, case folding included, a bracket
   that never closes or names a class git does not know matching nothing, a UTF-8 byte order mark at the start of a
   file skipped and each line read up to its first NUL, checks every path of the manifest whatever the rules say, and
   streams one record per change: a header of up to 64 KiB (path, added, modified or deleted, file or link,
   executable, size, SHA-256, a link's target), then a file's bytes, read once so that they are the ones it hashed.
   While it hashes it sends a progress record every 5 seconds. A file that goes or changes kind while it is read is
   left out, or deleted when it is gone.
   On Windows, a manifest link is unchanged while its file holds its target, and becomes a file otherwise. A name
   that is not UTF-8 is left out, hex-escaped. Past 50,000 changes, 100 MiB for a file or 2 GiB in all, the agent
   leaves a change out and lists it. The host takes a path that is relative, UTF-8, with no NUL, no empty, `.` or
   `..` component and no `.git` component ignoring case, 4,096 bytes at most; it checks each body's SHA-256, and the
   same limits. It ends the diff with an error on anything else, which is a broken protocol, as is a body over 100
   MiB, a stream over 3 GiB or over 64 MiB of what was left out. A path that git apply refuses (git's `verify_path`
   with `core.protectHFS` and `core.protectNTFS`: another spelling of `.git`, or of `.gitmodules` for a link) is left
   out of the patch and listed. Bodies land in the bundle's `workspace/returned/` by their SHA-256, never in memory.
9. **The diff.** The host writes it in git's format, as bytes: `diff --git`, `new file mode`, `deleted file mode`,
   `old mode` and `new mode`, `index` with the full blob names in the repository's object format, unified hunks with
   3 lines of context and `\ No newline at end of file`, links as mode `120000` with their target, and
   `GIT binary patch` with forward and reverse `literal` hunks for a file with a NUL in its first 8,000 bytes. zlib's
   header and Adler-32 wrap `COMPRESSION_ZLIB`'s output. Names with `"`, `\` or control characters are quoted as git
   quotes them. Lines are compared with Myers' algorithm up to 10,000 edits and 8 MiB a side, then the file is one
   hunk. No renames: a move is a delete and an add. It streams to a file beside the output and is renamed into place,
   with the report beside it as `.json`. The CLI's default is `<machine>-<time>.patch` in the current folder; MCP and
   the diffs of point 11 write to `~/Library/Application Support/OSMates/Workspaces/<machine>/`. It applies with
   `git apply` to the folder as it was at the push, and with `--3way` where the repository has the baseline's blobs.
   Diffs are against the baseline, so a later one holds an earlier one's changes too. OSMates applies nothing.
10. **The report.** It lists the counts, every changed file, the return path files by group, links added or changed
    with their targets, every added or modified file that is executable, what was left out and why, and names that
    differ only in case or Unicode normalization. Rules match a path ignoring case, at any depth unless rooted:

    | Group | Paths |
    |---|---|
    | hooks | `.husky/**`, `.githooks/**`, the push's `core.hooksPath` inside the tree, `.pre-commit-config.yaml`, `lefthook.yml`, `lefthook.yaml`, `.lefthook.yml`, `lefthook-local.yml`, `.lefthook/**` |
    | git | `.gitattributes`, `.gitmodules`, `.lfsconfig` |
    | agents | `CLAUDE.md`, `CLAUDE.local.md`, `.claude/**`, `AGENTS.md`, `GEMINI.md`, `.gemini/**`, `.mcp.json`, `.cursor/**`, `.cursorrules`, `.windsurfrules`, `.codex/**`, `.vscode/mcp.json`, `.github/copilot-instructions.md`, `.github/instructions/**`, `.github/prompts/**` |
    | ci | `/.github/workflows/**`, `/.github/actions/**`, `/.gitlab-ci.yml`, `/.circleci/**`, `/Jenkinsfile`, `/azure-pipelines.yml`, `/.buildkite/**`, `/bitbucket-pipelines.yml`, `/.travis.yml`, `/.drone.yml` |
    | editor and shell | `.vscode/tasks.json`, `.vscode/launch.json`, `.vscode/settings.json`, `.idea/**`, `.zed/**`, `*.code-workspace`, `.devcontainer/**`, `.envrc`, `.mise.toml`, `mise.toml`, `.tool-versions` |
    | build | `Makefile`, `GNUmakefile`, `*.mk`, `package.json`, `.npmrc`, `.yarnrc`, `.yarnrc.yml`, `.yarn/releases/**`, `.yarn/plugins/**`, `.pnpmfile.cjs`, `bunfig.toml`, `deno.json`, `deno.jsonc`, `Cargo.toml`, `build.rs`, `.cargo/config`, `.cargo/config.toml`, `rust-toolchain`, `rust-toolchain.toml`, `setup.py`, `setup.cfg`, `pyproject.toml`, `conftest.py`, `*.gradle`, `*.gradle.kts`, `gradle/wrapper/**`, `gradlew`, `mvnw`, `.mvn/**`, `pom.xml`, `Package.swift`, `Podfile`, `Gemfile`, `Rakefile`, `Vagrantfile`, `*.xcodeproj/project.pbxproj`, `*.xcodeproj/xcshareddata/xcschemes/*.xcscheme`, `*.xcworkspace/xcshareddata/xcschemes/*.xcscheme`, `CMakeLists.txt`, `*.cmake`, `meson.build`, `BUILD`, `BUILD.bazel`, `WORKSPACE`, `.bazelrc`, `justfile`, `Taskfile.yml`, `Taskfile.yaml`, `compose.yaml`, `compose.yml`, `docker-compose.yml`, `docker-compose.yaml` |

11. **Nothing is lost.** A stop of an ephemeral machine with a workspace takes the diff first, whoever asks for it:
    `vm stop`, `vm_stop`, the machine window's Shut Down, which goes to osmatesd's stop for such a machine, or the end
    of the process that created it or MCP session. The stop answers at once and names where the diff goes; the machine is
    stopping meanwhile, and ADR-0060's bound starts once the diff ends. The person's pause ends first, as it does for
    any stop ([ADR-0048](0048-the-machine-window.md) point 15), and the machine stays stopping while its worker reports
    it running. A pause from the host stays: the stop names no diff, and the machine is kept with the pause as the
    reason. A push or a diff under way ends first. When the agent does not answer within 10 seconds, the program sends
    nothing for 60 seconds, the whole takes more than 30 minutes, or the diff fails, the machine stops and is kept with
    its workspace outstanding, and its events say why.
    A forced stop, the window's Force Stop among them, takes no diff and keeps it the same way. A stop never fails
    over a workspace. A machine that stopped without OSMates stopping it, as when its guest shut down or the worker
    ended, is kept too, and a daemon that starts again keeps it. `osmates workspace diff` starts a stopped machine
    without a window, waits for its agent and not for its network, takes the diff and stops it as any stop does, forced
    past ADR-0060's bound only for a throwaway clone, which it then deletes; `vm delete` drops it with its workspace.
    The app shows a notification, with Show in Finder, for each diff OSMates took at a stop. This amends point 5 of
    ADR-0033 and point 4 of ADR-0060.
12. **Runs and the agent sandbox.** `osmates run --workspace folder[:guest path] [--diff <file>]` and `vm_run`'s
    `workspace` push it after the start, before `--copy-in`, and take the diff after `--copy-out`, whether the program
    succeeded or not. The run tells the stop its diff is taken, or, when the run was cancelled, that the workspace goes
    with the clone. A diff that fails fails the run; the clone's stop takes the diff once more and, if that fails too,
    keeps the clone, which the error names. This amends point 7 of ADR-0033. `vm clone <source> <name> --preset
    agent-sandbox` makes an ephemeral clone with no shares and the clipboard off; its workspace goes in with `workspace
    push` once it runs. The preset will also get the egress allowlist and the guest's screen lock; until then `vm info`
    says its network is the source's.
13. **MCP.** `vm_workspace_push` and `vm_workspace_diff` are jobs. As ADR-0077 has it, a push is a copy to the guest
    of its folder, a diff a copy to the Mac of its output or OSMates' folder of diffs, and `vm_run`'s `workspace` adds
    both to the run's copies. A diff of a stopped machine starts and stops it too, and deletes a throwaway clone, so it
    needs the lifecycle scope and asks before it deletes a machine the client did not make. `vm_clone` takes `preset`.
    A result carries the report, the patch's path and size, and up to 256 KiB of the patch, decoded for reading only.
    Paths, names, link targets, reasons and the patch come from the guest; the text a terminal shows has their control
    and bidi characters escaped, and the JSON and the patch keep them exact. An agent's stop always takes the diff,
    whatever its request says. No tool adds, removes or mounts shares again.
14. **Where the code lives.** The domain has the manifest, the agent's stream with its bounds, the return path rules,
    the line diff and the patch writer, the share generation and the preset. The application has `WorkspaceSync` in
    `osmatesd`, `ShareEventReplay` in the runner, and the ports `HostGit` and `FolderWatcher`. Their adapters,
    `SystemGit` and `FSEventsFolderWatcher`, are in `OSMatesPlatform` with `HostFiles`' clones; the baseline and the
    returned bodies are in the bundle's `workspace/`, which a delete takes with the bundle and a clone never copies.
    The worker's composition root hands `VirtualizationEngine` the file server's folder check. The app has one delegate
    of the notification center, `AppNotifications`, which routes agents' questions and taken diffs, since the center
    has one delegate and one set of categories.

## Consequences

- The library's Linux and macOS machines take `vm set --share` while they run; their guests see the shares under
  `/mnt/osmates` and `/Volumes/osmates` once the agent mounted them. A macOS machine without its agent needs `sudo
  mount_virtiofs osmates /Volumes/osmates` by hand, and `vm info` says its shares are not mounted.
- A Linux machine made before this keeps its account's user ID: a share's files are the Mac user's ID there, and its
  account writes them only through modes that let it.
- A replay sets the time a file already has: the Mac's file keeps its modification time and gets a new change time.
  A guest write between the agent's read and its set, a few microseconds, is the one case where the time steps back.
- A deletion on the Mac reaches the guest as a change of its folder, not as `IN_DELETE`. A creation is `IN_MODIFY` of
  the new name in its folder, which libuv reports as a change.
- On Virtualization.framework a deletion directly in a share's root reaches no watcher in the guest, since the
  framework refuses a time on that folder; one in a folder below it does.
- On Virtualization.framework a guest's own write to a share comes back once more as a change; on the engine it does
  not.
- A program in the guest that writes many files into a share, as a package install, makes as many replays, each a
  request to the share; over 2,048 in 100 ms they become one per folder.
- Content the guest still shows stale after a replay comes right with `vm remount-shares`, once nothing in the guest
  uses the mount point; while something does, the remount fails. A new set of shares then stays on the mount in use,
  with what that mount cached, when it lists the set; when it does not, the mount fails and `vm info` names the shares
  the guest has not mounted.
- A snapshot and a revert cover the disks, not the shares, as on the engine.
- On Virtualization.framework a memory snapshot's revert keeps the shares, but the restored share device has none of
  the files the guest had open at the save: a program's reads and writes through them fail until it opens them again.
  The engine's file server saves and opens them again (ADR-0064).
- A repository a machine can write through a share cannot be a workspace: its guest could write the configuration
  that the Mac's git reads. The person's own git commands in such a repository run what that guest wrote there.
- A workspace push copies what `git status` would show, untracked files that no rule ignores among them, and the
  repository's objects and refs with its hooks. Remote URLs keep no credentials; reflogs, `FETCH_HEAD`, worktree
  configs and every other setting of the Mac stay out, and the guest's git has no identity from the Mac.
- The baseline costs nothing until the Mac changes the files it cloned; then it keeps their old blocks until the
  machine is deleted or the workspace replaced.
- Commits made in the guest come back as one diff, without their messages. A change to `.git` never comes back.
- Two names that differ only in case or in Unicode normalization come back as two files, which `git apply` on the
  Mac's default volume refuses; the report names them.
- `git apply` converts line endings and runs filters as the Mac's config and the tree's `.gitattributes` say. A
  guest that changed `.gitattributes` or `.lfsconfig` changes what applying does; the report lists both.
- A sandbox whose guest shut itself down, or whose agent did not answer at its stop, stays on disk until its diff is
  taken or it is deleted.
- On Windows a link of the workspace is a file holding its target; a program there that writes to it turns it into a
  file in the diff.
- `osmatesd` reads the workspace, so macOS asks once for a folder in Documents, Desktop or Downloads, as for `vm copy`.
- A diff hashes every file of the copy in the guest: seconds for a large tree, or minutes for a very large one on a
  slow guest, which a stop's 30 minutes bound.
- The rules know the files listed in point 10, every executable and every link; a program that runs another file of
  the tree on the Mac is not caught.

## Amendments

- Amends [ADR-0043](0043-shared-folders.md) point 5 (a time equal to the file's at 100 ns is left as it is), point 7 (machines on
  Virtualization.framework refuse shares) and point 9 (`sharesRoot` is the mount point on Linux and macOS);
  [ADR-0033](0033-clones-and-runs.md) points 5 and 7 (an ephemeral machine whose workspace did not come out is kept, and a throwaway
  run takes a workspace); [ADR-0015](0015-linux-machines-from-cloud-images.md) point 7 (the account's user ID); [ADR-0013](0013-live-snapshots.md) point 4 (shares are set
  before a restored machine resumes); [ADR-0060](0060-stops-wait-for-windows-servicing.md) point 4 (an ephemeral machine's bound starts after its
  diff); [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1 (the suite's `workspace` and `share-events` steps); [ADR-0079](0079-snapshots-and-machine-settings.md) point 8 (the
  Settings window's shares on every library machine).
- Adds `share/mount`, `share/replay` and the program `osmates-agent workspace changes` to [ADR-0032](0032-agent-protocol-2.md); machines get them through the
  agent's own update ([ADR-0040](0040-guest-agent-updates-itself.md)). Programs it starts in the guest are followed as [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) has it.
- Adds `vm_workspace_push` and `vm_workspace_diff` to the guest group of [ADR-0036](0036-mcp-surface.md) point 1, 37 tools, and to the
  `host_transfer` row of [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 3. The agent sandbox preset still needs its egress allowlist and
  screen lock.
- Point 12 is amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a run's clone the person took from the agent stops only once they let
  it go, and that stop takes the diff its run did not take.
- Amended by [ADR-0093](0093-daemon-updates-restore-running-machines.md): a macOS machine gets the `MacGuestTools` share only at a cold boot whose last run saw
  no answer from its agent; a suspension and a snapshot with memory record whether their run had it.
- Point 12 is amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): the agent sandbox preset records agents' sessions.
- Point 12 is amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: the agent sandbox preset keeps none of the
  source's credential grants, even one made for clones.
- Point 4 is amended on 2026-10-28, after guest checks where a deletion directly in a share's root reached no
  watch: Virtualization.framework's virtio-fs refuses a time on a share's own folder, the root of the share in
  the guest, so the agent's replay of it failed every time. A probe on a library Debian 13 machine got
  `EPERM` for `utimensat` and `futimens`, with the Mac's time and with `UTIME_NOW`, as root and as
  the account through `setfsuid`, and a watch of the share's root heard nothing of the Mac's deletions
  there. A macOS guest was not probed; it uses the same device. On Virtualization.framework the worker replays
  nothing for a share's own folder: a deletion directly in it, and a change there that more than 2,048 paths
  collapse to, reach no watcher in the guest. A deletion one folder down replays that folder, which the watch
  hears. The engine's file server takes the time, so the engine replays the share's folder as before.
  [ADR-0102](0102-guest-content-is-marked-and-bounded.md) amends what a result carries: the workspace report first, its paths marked within 8 KiB, and
  what the 32 KiB budget leaves of the patch, not 256 KiB.
- Point 8 is amended by [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): the agent reads a folder's `.gitignore` as git does, never through a
  link, and `.git/info/exclude` only through plain folders and without a link, where git follows one; either is read
  only as a plain file and not past 100 MiB, and its rules are not applied otherwise. The wildmatch prunes as
  git's does.
- Point 11 is amended by [ADR-0110](0110-daemon-decides-app-delivers-notifications.md): osmatesd decides a diff's notification, which the app posts also when
  it was not running when the diff was taken.
- Point 7 is amended on 2026-11-02: the baseline reaches the guest with its files' holes as zeros
  ([ADR-0032](0032-agent-protocol-2.md) point 9). Before, Windows got a file with holes as its sparse map and data, under `GNUSparseFile.0/<name>`
  for a short ASCII name, and the diff would have shown it changed.
- [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): Point 8 is amended on 2026-11-03: gix-ignore 0.24.1 with gix-glob 0.29.1 was tried in place of
  the agent's matcher, the order of the ignore files kept in `Matcher`, in a measured comparison. Of git's
  t3070-wildmatch vectors (190, with and without case folding, 380 checks) the agent missed 15 and the crate
  none; the existing tests passed on both, the crate's once it ended a file with a newline as git does;
  release bytes went from 3,270,976 to 3,277,248 for Linux, from 1,608,192 to 1,613,824 for Windows and from
  1,502,848 to 1,519,376 for macOS; `cargo tree` went from 85 to 100 crates for Linux, from 33 to 50 for
  Windows and from 21 to 38 for macOS, none compiling C and every license in policy. Both grew, so the agent
  keeps its own matcher, which now answers as git's wildmatch on every vector. Against a transcription of
  git's wildmatch on 320,000 random checks, the agent's matcher now differs on none, the crate on 262 and the
  matcher before on 1,099.
- Point 12 is amended on 2026-11-09: the agent sandbox preset gets its egress allowlist and keeps the guest's screen
  on, which completes it.
  - Network: never open. An `open` source gives `allowlist` with `preset:packages`, `preset:github` and
    `preset:models`. An `allowlist` or `blocked` source keeps its mode and rules except `host` rules and ranges that
    overlap an address IANA marks not globally reachable, or 64:ff9b::/96, ::ffff:0:0/96 and 2002::/16, whose
    IPv4 the filter judges. With [ADR-0153](0153-guest-isolation-from-host-loopback.md)'s host boundary and the DNS strip of
    [ADR-0086](0086-worker-enforces-network-egress-policy.md) decision 12, nothing it inherits reaches the Mac or a local network. `vm clone` and
    `vm_clone` name the rules left out. A policy the request names (`--egress`, `--allow`, `egress_mode`) replaces
    it but is never `open`, and an agent's narrows the sandbox's own (ADR-0086 decision 13).
  - A clone's first start is from its disk, never from saved memory, so the run is filtered from its first frame
    (ADR-0086 decision 1), with decision 10's link checks on a shared network.
  - It stays a sandbox: osmatesd refuses, whoever asks, a clipboard other than off, a share and an egress change
    whose result is `open`, with the error `agentSandbox`. The Sharing pane and the window's Clipboard menu offer
    only Off, and Network Access has Open turned off.
  - Screen: once a run, osmatesd has the sandbox's agent turn the guest's idle timers and locks off.
    - Windows, as LocalSystem when the agent connects: a PowerShell script, by `powershell.exe`'s full path, runs
      `powercfg.exe /change` `monitor-timeout-ac`, `monitor-timeout-dc`, `standby-timeout-ac` and
      `standby-timeout-dc` 0, `/setacvalueindex` and `/setdcvalueindex SCHEME_CURRENT SUB_VIDEO VIDEOCONLOCK 0`,
      since a lock or sign-in screen otherwise turns the display off after 60 s (Microsoft KB 2835052), the same for
      `SUB_NONE CONSOLELOCK`, and `/setactive SCHEME_CURRENT`. It fails while a Group Policy under
      `HKLM\SOFTWARE\Policies\Microsoft\Power\PowerSettings` sets the display or sleep timeout. It sets
      `InactivityTimeoutSecs` under `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System`, the
      security option "Interactive logon: Machine inactivity limit", to 0 and exits 3010
      (`ERROR_SUCCESS_REBOOT_REQUIRED`) when it was set: Microsoft documents that a change needs a restart.
      osmatesd runs the script again only after the guest restarted.
    - Windows, for the account signed in at the screen: a script on that account's desktop
      ([ADR-0041](0041-programs-on-the-users-desktop.md), the name in the request's `user`) turns the screen saver
      and its password off with `SystemParametersInfo` (`SPI_SETSCREENSAVEACTIVE`, `SPI_SETSCREENSAVESECURE`,
      `SPIF_UPDATEINIFILE | SPIF_SENDCHANGE`), which the running session takes at once. It reads both back, and
      fails while `HKCU\Software\Policies\Microsoft\Windows\Control Panel\Desktop` has `ScreenSaveActive` 1.
    - macOS: `pmset -a displaysleep 0 sleep 0` as root, then for the account signed in at the screen
      `defaults -currentHost write com.apple.screensaver idleTime -int 0` in that account's session through
      `launchctl asuser`, the name passed to `sh` as `$1` and refused unless it is a name OSMates gives accounts.
    - Linux gets nothing: the library's desktops ship without a locker and with blanking off
      ([ADR-0136](0136-debian-desktop-creation-with-xfce.md), [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md)), and its other machines have no desktop.
    - These are the systems' settings, not a power assertion, so they hold across the guest's own restarts and need
      no agent change. The event `screenKeptOn` says the guest took them, `screenNotKeptOn` why not. The agent's
      next connection tries again what failed, for the account osmatesd last heard is signed in, since the runner
      says `signedIn` only when the account changes. A Group Policy is not overridden: the event names it.
  - [ADR-0033](0033-clones-and-runs.md) point 3, [ADR-0043](0043-shared-folders.md), [ADR-0045](0045-clipboard.md) and ADR-0086 decisions 1 and 13 are amended
    to match.
- Point 12 is amended by [ADR-0162](0162-template-for-agents.md) on 2026-11-09: a run or an agent sandbox that
  names no source is a clone of the template for agents.
- Point 10 is amended by [ADR-0168](0168-writable-shares-report-return-paths.md) on 2026-11-10: a writable share's
  return paths are the table's with `.git`'s hooks, configurations and pointer file and every repository's
  `core.hooksPath` inside the share; osmatesd notes them at a start and tells what changed at a stop or an agent
  session's end.

- Point 12 is amended by [ADR-0164](0164-free-pro-and-team-editions.md): making an agent sandbox, a clone with the preset, needs OSMates Pro; a sandbox made
  stays and starts in every edition.

- Point 12 is amended on 2026-11-11: Windows PowerShell started with `-EncodedCommand` writes its progress records
  to standard error as CLIXML, and a guest check on Windows 11 build 26300 read `#< CLIXML` and an `<Objs>` block
  around the reason in `screenNotKeptOn`. Every script `GuestCommand.powerShell` sends starts with
  `$ProgressPreference = 'SilentlyContinue'`, and the event's words go through `PowerShellStandardError`: the CLIXML
  line and the blocks' records are left out, the strings PowerShell wrote as text, an error record's lines among
  them, stay. The SSH key's authorization ([ADR-0056](0056-ssh.md)), a workspace's guest path check and the driver
  pass's service waits ([ADR-0114](0114-windows-driver-updates-and-display-recovery.md)) read Windows PowerShell's
  standard error the same way.
- Point 6 is amended on 2026-11-12: `xcode-select -p` and each git call end after 10 minutes, SIGTERM and then
  SIGKILL, and a git call that ran out refuses the push, naming the call. A real tree's listing ends well before.
- Point 12 is amended on 2026-11-22: both Windows scripts end with `exit 0` after their `try`. Without it, Windows
  PowerShell under `-EncodedCommand` exits 1 when the last command left `$?` false, as the account script's read of a
  policy key that is absent does, and a guest check saw every sandbox report `screenNotKeptOn` with no reason. A
  guest's restart makes osmatesd forget the account it last heard is signed in: the agent answers again before the
  runner hears the login screen, so after a restart the account's settings wait for the runner's next `signedIn`. The
  runner forgets the session it last heard at the restart too, so the first session after it says `loginScreen` or
  `signedIn`, also when the same account signed in again between two heartbeats.

Tests: `ReturnPathTests`, `WorkspaceCollisionsTests`, `GitPatchTests`, `Base85Tests`, `LineDiffTests`, `WorkspaceStreamTests`, `refusesAStreamPastWhatTheAgentSends`, `WorkspaceTests`, `GitConfigTemplateTests`, `MachinePresetTests`, `SharePathsTests`, `ShareGenerationTests`, `SharedFolderTests`, `MachineSettingChangeTests`, `CloudInitSeedTests.givesTheAccountTheMacUsersID`, `AgentOperationWorkspaceTests`, `AgentGateTests`, `anAllowedFolderCoversAWorkspace`, `anAgentsStopTakesTheDiff`, `anAgentsDiffOfAStoppedMachineNeedsTheLifecycle`, `WorkspaceSyncTests`, `aSplitIndexTakesItsSharedPart`, `leavesOutNamesGitApplyRefuses`, `aRevertToBeforeThePushForgetsTheWorkspace`, `ShareEventReplayTests`, `turnsItselfOffWhenTheGuestReadsStaleTimes`, `staysOnWhenOnlySomeItemsReadStale`, `VirtualMachineRunnerTests`, `setsTheSharesBeforeTheMachineStartsOrResumes`, `theAgentMountsEachNewSetOfShares`, `aMountThatFailsLeavesTheNewShareUnmounted`, `aMountInUseTakesTheNewShare`, `replaysTheMacsChangesOnceTheSharesAreMounted`, `VirtualMachineSupervisorTests.sharesMachinesOnVirtualization`, `VirtualMachineSupervisorWorkspaceTests`, `aStopAnswersBeforeItsDiffEnds`, `anAgentThatDoesNotAnswerKeepsTheMachineWithItsWorkspace`, `aStopOfASandboxThePersonPausedTakesTheDiff`, `aStopOfASandboxThePersonResumedMeanwhileTakesTheDiff`, `aStopOfASandboxTheHostHoldsKeepsItAndSaysWhy`, `anAgentThatFailsKeepsTheMachineWithItsReason`, `aListThatSendsNothingKeepsTheMachine`, `aDiffMayOutlastTheStopsBound`, `aStopsDiffHasABound`, `oneWorkspaceOperationAtATime`, `aDiffOfAStoppedMachineThatStaysIsNeverForced`, `anOwnersEndTakesTheDiff`, `JobQueueWorkspaceTests`, `takesTheWorkspaceOutAfterTheCommand`, `keepsTheCloneWhenTheDiffFails`, `deletesTheCloneWhenItsStopTakesTheDiff`, `discardsTheWorkspaceWhenCancelled`, `deletesACloneThatNeverStarted`, `HostFilesFromGuestTests.archivesAFileWithHolesWhole`, `MachineWindowModelWorkspaceTests`, `MachineSettingsModelTests`, `sharesOnEveryLibraryMachine`, `showsWhyTheGuestHasNotMountedAShare`, `LibraryModelTests.announcesOnlyTheDiffsTakenAtAStop`, `GuestAgentClientTests`, `mountsTheSharesAtTheMountPoint`, `refusesAMountElsewhere`, `replaysAndRefusesMoreAnswersThanItems`, `SystemGitTests`, `readsTheExcludesFileTheTreesGitReads`, `knowsASHA256RepositoryItsHooksPathAndAlternates`, `GitPatchCompatibilityTests`, `refusesTheNamesGitApplyRefuses`, `FSEventsFolderWatcherTests`, `HostFilesTests`, `clonesFilesAndLinksAndLeavesOutSpecialFiles`, `refusesAFolderSwappedForALink`, `buildsAGitFolderFromItsPlanOnly`, `refusesALinkOnTheWayIntoTheGitFolder`, `renamesEntriesButNotLinkTargets`, `FUSEServerTests.leavesATimeEqualAtAHundredNanoseconds`, `VirtualMachineConfigurationBuilderTests`, `VirtualMachineToolboxWorkspaceTests`, `escapesWhatTheGuestNamed`, `quotesThePatchForTheShell`, `saysWhenTheGuestHasNotMountedASharesOrHearsNoEvents`, `WindowsSuitePlanTests`, `ignores_as_gitignore_says`, `escapes_and_trailing_spaces`, `folds_case_when_the_guest_does`, `matches_git_t3070_vectors`, `follows_git_beyond_t3070`, `skips_a_byte_order_mark`, `reads_a_line_up_to_a_nul`, `cannot_reinclude_under_an_excluded_folder`, `checks_every_listed_path_even_if_ignored`, `leaves_out_special_files_and_nested_repositories`, `leaves_out_names_that_are_not_utf8`, `streams_changes_with_their_digests`, `fails_when_the_root_is_gone`, `links_and_modes`, `a_folder_swapped_for_a_link_is_not_followed`, `a_file_gone_while_it_is_read_is_left_out`, `keeps_within_the_hosts_bounds_and_says_it_is_alive`, `replays_only_an_unchanged_time`, `refuses_a_path_outside_the_shares`, `mounts_again_when_the_generation_differs`, `a_mount_in_use_takes_a_new_set_it_lists`, `a_mount_names_a_bounded_set`, `a_replay_takes_a_bounded_batch`, `extracts_links_as_files_owned_by_the_account`, `a_replay_reaches_an_inotify_watch`, `a_replay_reaches_a_kqueue_watch`, `a_link_file_holding_its_target_is_unchanged`, `IntegrationTests.CloudImages`, `sharesAFolderUnderAGitWorkload`, `replaysTheMacsChangesToAWatcher`, `keepsSharesThroughAMemorySnapshot`, `IntegrationTests.AgentCore`, `takesASandboxWorkspaceOutAsADiff`, `keepsASandboxThatStoppedByItself`, `takesThePausedSandboxsDiffAtItsStop`, `runsWithAWorkspace`, `IntegrationTests.MacOS.checksMacOS`, `ShareEventReplayTests.aDeletionInAShareRootReplaysTheRootOnTheEngineOnly`, `SharePathsTests.knowsAShareFolderFromWhatItHolds`, `workspace`, `share-events`, `AgentSandboxTests`, `aSandboxOfAnOpenMachineReachesOnlyThePresets`, `aSandboxKeepsALimitedSourcesRulesButNotTheMacsNorALocalNetworks`, `aSandboxTakesThePersonsPolicyButNeverAnOpenOne`, `aSandboxRefusesAClipboardAShareAndAnOpenNetwork`, `aWindowsSandboxKeepsItsScreenOnOnce`, `aMacOSSandboxTurnsSleepAndItsAccountsScreenSaverOff`, `aScreenSettingThatFailsIsSaidAndTriedAgain`, `theWindowsAccountCommandRunsOnItsDesktop`, `aWindowsSourceThatLocksWhenIdleIsSaidAndTriedAgainAfterARestart`, `aMacOSAccountsSettingThatFailedIsTriedAgainWhenItsAgentConnectsAgain`, `aLoginScreenEndsTheAccountsTries`, `AgentGateTests.anAgentsSandboxIsNeverWiderThanThePresetGivesIt`, `EgressToolTests.aSandboxSaysItsNetworkAndWhatItLeftOut`, `MachineSettingsModelTests.anAgentSandboxKeepsItsClipboardSharesAndNetworkClosed`, `MachineWindowMenusTests.aSandboxOffersOnlyAClipboardThatIsOff`, `AgentSandboxTests.aWindowsFailureLeavesPowerShellsRecordsOut`, `PowerShellStandardErrorTests`, `SSHAccessTests.aFailedWindowsScriptSaysWhatWithoutPowerShellsRecords`, `WorkspaceSyncTests.aWindowsPathCheckThatFailsSaysWhyWithoutPowerShellsRecords`, `powershell-stderr`, `AgentSandboxTests.bothWindowsScriptsEndWithAnExplicitExit`, `aRestartedSandboxWaitsForItsAccountToSignInAgain`, `VirtualMachineRunnerTests.saysTheSameAccountSignedInAgainAfterARestart`.

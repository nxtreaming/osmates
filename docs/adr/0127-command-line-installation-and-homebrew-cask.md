---
status: accepted
date: 2026-10-31
---

# ADR-0127: osmates goes on the PATH through a link the app makes in ~/.local/bin, and a Homebrew cask links it too

## Context

- The command is `OSMates.app/Contents/Helpers/osmates`. It finds its app from its own path with links resolved
  (`AppSignature.launchPath`), so it runs the same through a link. The guide gives an alias.
- A login shell's PATH starts from `/etc/paths`, then `/etc/paths.d`, through path_helper(8), which `/etc/zprofile`
  runs. `/usr/local/bin` is the first line of `/etc/paths`. Root owns `/usr/local`; a new data volume has it empty, with
  no `bin`. `/opt/homebrew/bin` is Homebrew's.
- Writing there as root from an app: `NSWorkspace.requestAuthorization(to: .createSymbolicLink)` needs the
  `com.apple.developer.security.privileged-file-operations` entitlement, which Apple grants through a request form,
  and cannot remove what it made. `AuthorizationExecuteWithPrivileges` is deprecated in favour of a launchd helper.
  `SMAppService.daemon(plistName:)` registers a root LaunchDaemon that the person approves. Apple's TN2065 says to
  avoid AppleScript's `with administrator privileges` unless one must.
- The XDG Base Directory specification: "User-specific executable files may be stored in `$HOME/.local/bin`".
  macOS puts no folder of the person's on the PATH. Other tools install into `~/.local/bin` and add it to the PATH
  only when it is missing, so they may come to rely on lines OSMates added; `ClientRegistrar` looks for `claude` there.
- zsh(1): a login shell reads `/etc/zprofile`, then `$ZDOTDIR/.zprofile`; `.zshrc` only when interactive. bash(1): a
  login shell reads the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists. fish reads
  `$__fish_config_dir/conf.d/*.fish`, `~/.config/fish/conf.d` unless `XDG_CONFIG_HOME` moves it; `fish_add_path`
  skips a folder already on the PATH or missing.
- OSMates edits the person's files only when asked, with the file and its backup named, and removes exactly what it
  added: the `Include` in `~/.ssh/config` ([ADR-0056](0056-ssh.md) point 8), a switch in Settings > General, through
  `ConfigurationFileWriter`.
- Sparkle, a drag in Finder and Homebrew replace the bundle at its path. `BundleProgram` lets `osmatesd`'s LaunchAgent
  follow an app the person moves. A link names a path, and a link to a missing file cannot be run: the shell answers
  before any code of OSMates. `_NSGetExecutablePath` gives the path the process was started by, which may be a link.
- `OSMatesClients` depends on Application and Domain only; `AppSignature` is in `OSMatesPlatform`.
- Homebrew: `binary` links a file of the app into `$(brew --prefix)/bin`. `uninstall quit:` and `launchctl:` also run
  at `brew upgrade` and `brew reinstall`. Its Sparkle livecheck keeps items of every channel and passes a block named
  `items` all of them. It loads casks only from a tap. It marks an app it installs as not to be translocated. On Apple
  silicon, casks install without developer tools. It names macOS 27 `:golden_gate`; `depends_on macos:` with a symbol is
  a minimum.
- GitHub: `GITHUB_TOKEN` is limited to the repository of the CI job; a deploy key grants access to a single
  repository, with write access when added so; scheduled CI jobs in a public repository stop after 60 days without
  activity.

## Decision

1. **The link.** Settings makes `~/.local/bin/osmates`, a symbolic link to this app's `Contents/Helpers/osmates`, the
   bundle's path with links resolved. It is per person, as `osmatesd` and the library are, and needs no
   administrator. `~/.local` and `~/.local/bin` are made with mode 0755 when missing. The link is made under a
   temporary name beside its place and renamed over it, so a replaced link is never missing. An OSMates command is a
   link whose target ends in `<name>.app/Contents/Helpers/osmates`; anything else at that path is the person's, and
   OSMates never replaces or removes it. OSMates writes neither in `/usr/local/bin` nor in `/opt/homebrew/bin`.
2. **The PATH.** A second switch adds `~/.local/bin` to the PATH in the startup file of the person's login shell,
   from `getpwuid(getuid())`:
   - zsh: `~/.zprofile`;
   - bash: the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists, or `~/.bash_profile`;
   - fish: `~/.config/fish/conf.d/osmates.fish`, a file of OSMates' own;
   - another shell: no file; Settings names the folder to add.

   zsh and bash get two lines at the end, after a blank line:

   ```sh
   # OSMates: Settings > General > Command Line removes these two lines.
   case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) export PATH="$PATH:$HOME/.local/bin" ;; esac
   ```

   A file the change makes starts with `# OSMates made this file; Settings > General > Command Line removes these two
   lines and it.` instead. fish's file holds `# OSMates made this file; Settings > General > Command Line removes it.`
   and `fish_add_path --path --append ~/.local/bin`. The folder goes at the end of the PATH, so it shadows no command,
   and only once. `ShellPathEditor` writes as `SSHConfigEditor` does: `<file>.osmates-backup` keeps the file before,
   `ConfigurationFileWriter` writes it, a file's CR LF stays, and a file that cannot be written gets the lines to add
   at its end by hand. Turning the switch off removes the two lines and the blank line before them, and a file the
   switch made once nothing else is in it. OSMates does not run the person's shell to read its PATH, since startup
   files may wait for a terminal.
3. **What the app reads.** `lstat` and `readlink`, never following: `~/.local/bin/osmates`; `/opt/homebrew/bin/osmates`,
   Homebrew's when `/opt/homebrew/Caskroom/osmates` exists; `/usr/local/bin/osmates`, a link made by hand; the other
   commands in `~/.local/bin`; whether the lines are in. The personal link is to this app, to another copy (its version
   read from its signature through a closure the app gives, or none when it is gone), not an OSMates command, or
   missing. Linking is off from a disk image, a read-only volume or a translocated copy, as Register is
   ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 9), and while `osmatesd` of another build runs
   from another copy.
4. **Settings > General > Command Line**, after SSH:
   - Homebrew's link and no personal one: a row "/opt/homebrew/bin/osmates", "From Homebrew. brew uninstall --cask
     osmates removes it with OSMates.";
   - the hand-made link and no personal one: "/usr/local/bin/osmates", "You made this link. Remove it with sudo rm
     /usr/local/bin/osmates.";
   - otherwise two switches. "osmates in Terminal": "Links ~/.local/bin/osmates to this copy of OSMates. Updates keep
     the link working."; on, it says a move needs one open, and asks for the PATH switch while that is off; for another
     copy it names that copy and its version, and turning it on points the link here; for a file that is not
     OSMates', for a read-only place and for another copy that runs the service it is off, with why. "Add
     ~/.local/bin to the PATH": "Adds two lines to the end of ~/.zprofile, after copying it to
     ~/.zprofile.osmates-backup. Turn this off to remove exactly those lines.", or the made-file and fish words; it
     names the other commands in `~/.local/bin`, which use the lines too: "~/.local/bin also holds claude and uv."

   The switches are independent: the link switch never touches the lines, which other tools may rely on, and the
   PATH switch never touches the link. A file that cannot be written shows its lines, selectable, with Copy; another
   failure shows its explanation, as SSH's does.
5. **Updates and moves.** Sparkle and a drag replace the bundle at its path, so the link reaches the new build at once;
   a command that starts during the swap already says to run it again. After the launch's first update check, unless
   the app runs a command, runs from a read-only place, was replaced, or another copy of another build runs the
   service, the app points a `~/.local/bin/osmates` whose OSMates is gone at itself, as `BundleProgram` follows a moved
   bundle. It never changes a link that resolves, a link in another folder, or the lines. A Debug build does it only in
   a UI test's home.
6. **Another copy.** A link to a copy that is gone runs nothing: zsh prints `command not found: osmates` and exits 127,
   and the guide says to open OSMates once. A link to another copy runs that copy's `osmates`. When `osmatesd` of
   another build answers from another path, the command prints:

   ```
   osmates: This osmates is OSMates 0.3.0 at /Users/alex/Downloads/OSMates.app, and OSMates 0.4.0 at /Applications/OSMates.app runs the service.
   Use the osmates of the copy that runs the service.
   To run this command with it: '/Applications/OSMates.app/Contents/Helpers/osmates' vm list
   To point osmates at it: ln -sfn '/Applications/OSMates.app/Contents/Helpers/osmates' ~/.local/bin/osmates
   ```

   and exits 1, since running it later changes nothing; `vm exec` and `osmates run` exit 125, their own failure, so it
   is not taken for the program's status. The last line comes only when the process started through a link in
   `~/.local/bin`. `osmates mcp` answers its calls with the first two lines, without `osmates: `, and
   `To register this agent with it: '/Applications/OSMates.app/Contents/Helpers/osmates' mcp install <client>`. Its
   handoff runs the resolved `osmates` of the copy whose build it checked, never the link. The same path with another
   build keeps ADR-0093 point 15.
7. **No command for it.** `osmates` has no subcommand to install itself. For every account at once, the guide gives
   `sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/OSMates.app/Contents/Helpers/osmates
   /usr/local/bin/osmates`, which Settings then shows as made by hand.
8. **The cask.** `scripts/release/homebrew/osmates.rb`:

   ```ruby
   cask "osmates" do
     version "@VERSION@"
     sha256 "@SHA256@"

     url "https://github.com/osmates/osmates/releases/download/v#{version}/OSMates-#{version}.dmg"
     name "OSMates"
     desc "Linux, Windows and macOS virtual machines that AI agents can drive"
     homepage "https://osmates.com/"

     livecheck do
       url "https://downloads.osmates.com/appcast.xml"
       strategy :sparkle do |items|
         items.find { |item| item.channel.nil? }&.short_version
       end
     end

     auto_updates true
     depends_on arch: :arm64
     depends_on macos: :golden_gate

     app "OSMates.app"
     binary "#{appdir}/OSMates.app/Contents/Helpers/osmates"

     # Machines, keys, grants and the audit trail in ~/Library/Application Support/OSMates are never zapped.
     zap trash: [
       "~/Library/Caches/com.osmates.OSMates",
       "~/Library/Caches/com.osmates.OSMates.CLI",
       "~/Library/Caches/com.osmates.OSMates.Worker",
       "~/Library/Caches/OSMates",
       "~/Library/HTTPStorages/com.osmates.OSMates",
       "~/Library/HTTPStorages/com.osmates.OSMates.Daemon",
       "~/Library/Preferences/com.osmates.OSMates.Daemon.plist",
       "~/Library/Preferences/com.osmates.OSMates.plist",
       "~/Library/Preferences/com.osmates.OSMates.Worker.plist",
       "~/Library/Saved Application State/com.osmates.OSMates.savedState",
       "~/Library/Saved Application State/com.osmates.OSMates.Worker.savedState",
     ]
   end
   ```

   - The disk image is the release's asset on GitHub, under the tag `v<version>` a release of the default channel has.
     Homebrew checks a URL whose host is not the homepage's on its own, and deprecates `verified:`, so the cask names
     none. The livecheck reads every build's feed, the app's `SUFeedURL`.
   - `auto_updates`: Sparkle updates the app, so `brew upgrade` leaves it unless `--greedy`.
   - The livecheck leaves out beta items, which Homebrew's Sparkle strategy would take.
   - No `uninstall` stanza: `quit:` and `launchctl:` would also end `osmatesd` under running machines at an upgrade,
     and ADR-0093 finishes a replacement when the new app opens. The guide's uninstall steps, Unregister first, still apply.
   - `zap` removes preferences (the stored license among them), saved windows, the caches of the app, `osmates` and
     the worker, Sparkle's, downloaded images and job output, and URL storage. Never the library, nor the link and lines
     of points 1 and 2.
9. **The release step.** `scripts/release/cask.sh write <dmg> <folder>` fills the version and the disk image's SHA-256.
   `release.sh` runs it after `verify_dmg` for a release on the default channel, so a broken template stops the
   release, and keeps `osmates.rb` in the job's artifact; a beta writes none. For the tap, the cask is written again
   from the published disk image (point 10).
10. **The tap.** `osmates/homebrew-tap`, with `Casks/osmates.rb`: `brew install --cask osmates/tap/osmates`. After a
    release of the default channel is published, its disk image is downloaded from its GitHub release, `cask.sh write`
    fills the cask from it, `cask.sh check --online` checks it against the published files, and it is committed to the
    tap by hand. The guide's Homebrew section comes with the tap's first cask: the first releases are betas, which get
    none. No cask for the beta channel.
11. **Checks.** `scripts/test/test-cask.sh`, in `make test` with no Homebrew
    ([ADR-0006](0006-project-structure-and-tooling.md)): the rendered file has the version and checksum and no
    placeholder, `ruby -c` takes it, its disk image URL is the release's on GitHub and its livecheck URL every build's
    feed, and no zap path names `Application Support`. `make cask-check`, in a CI job that runs when the cask's files
    change: the cask in a throwaway tap, `brew style` and `brew audit --cask --strict`, then `brew livecheck` against a
    fixture appcast with a stable 0.3.0 and a newer beta 0.4.0, served on 127.0.0.1, which must answer 0.3.0. A change
    in Homebrew fails that CI job, never a release.
12. **Layers.** Domain: `CommandLineEntry`, `CommandLineLink`, `CommandLineScan` and `CommandLineState`.
    `OSMatesClients`: `CommandLineLinker`, `ShellPathEditor` and `CommandLineCopy`. Presentation: `CommandLineModel`
    over `CommandLineSetup` and the update's situation, one write at a time, and only its latest read shown. The app
    composes them with the person's home, or with `-TestClientHome`'s in a Debug UI test, and refreshes the model at
    each change of the update's situation. `OSMatesCLI/CommandBuild.swift` picks point 6's lines.

## Consequences

- Two switches, no password; each names the file it changes and its backup, and removes exactly what it added.
- Terminal windows opened after both switches are on find `osmates`; windows already open do not.
- Each account links its own, as each registers its own `osmatesd`. For every account at once, the guide gives `sudo`
  lines for `/usr/local/bin`, and Settings shows that link.
- After a move, the command line fails until the app opens once.
- Turning the link off leaves the PATH lines, harmless and guarded, until the person turns them off too.
- With `ZDOTDIR` set for zsh, or `XDG_CONFIG_HOME` for fish, the shell never reads the file the switch writes, though
  the switch shows on. The guide says to add `~/.local/bin` to the PATH by hand then.
- After `brew uninstall --zap`, Homebrew's own cache keeps the disk image it downloaded until `brew cleanup`.
- Homebrew installs the app and the command together. The cask's version trails Sparkle's updates, as `auto_updates`
  means. Nothing is on Homebrew until the repository is public and a release on the default channel exists.

## Alternatives

- The app writing in `/usr/local/bin`: through an entitlement Apple grants on request, a root LaunchDaemon approved in
  System Settings for one link, or a shell run as root through AppleScript. None is worth one link.
- `/etc/paths.d/osmates` naming `Contents/Helpers`: root again, puts `osmatesd` on the PATH, and breaks when the app
  moves.
- A shell script in place of the link: it could print when the app is gone, but the link keeps `osmates`'s own path,
  which the update's checks use.
- One switch for the link and the lines, or a sheet before writing: turning the link off would take away lines other
  tools use, and the sheet is heavier than the SSH switch beside it.
- Running the person's shell to read its PATH, or editing `~/.zshrc`, which only interactive shells read.
- A scheduled job in the tap that bumps from the appcast: GitHub stops it after 60 quiet days.
- An `uninstall` stanza, and a cask for betas.

## Amendments

- This decision changes point 15 of [ADR-0093](0093-daemon-updates-restore-running-machines.md): a command of
  another copy of OSMates than the one whose `osmatesd` runs names both copies and exits 1, or 125 from `vm exec`
  and `osmates run`, instead of 75 with the words of an unfinished update; the MCP handoff runs the copy it checked;
- This decision changes point 8 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): `make release` also writes the Homebrew
  cask of a release on the default channel, beside `feed/` and not in it, and the release CI job commits it to the
  tap once the tap is set up.
- Points 8, 9 and 11 are amended in place by
  [ADR-0154](0154-beta-updates-and-release-announcements.md)
  (2026-11-05): `release.sh` has no downloads URL of its own and hands `cask.sh` its `OSMATES_DOWNLOADS`; a release of
  the default channel has its feed at `<downloads>appcast.xml`, which the cask's livecheck reads, and never
  osmates.com's gated routes.
- Points 3 and 4 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): the section is a pane of its own, Settings > Command Line, with osmates in
  Terminal, the PATH switch and, under SSH, ssh by Name; a line to add by hand is a form row with Copy, not a group box,
  which clipped its last line. The startup files' markers name it: "# OSMates: Settings > Command Line removes these two
  lines.", "# OSMates made this file; Settings > Command Line removes these two lines and it." and fish's "# OSMates
  made this file; Settings > Command Line removes it.".
- Points 9, 10 and 11 are amended on 2026-12-01: no GitHub Actions job makes releases, so there is no `tap` job,
  `TAP_DEPLOY_KEY` or `HOMEBREW_TAP`. After `make publish`, `scripts/release/cask.sh check --online` checks a
  default-channel release's `osmates.rb` against the published files, and it is committed to the tap by hand.
- Points 8, 9 and 11 are amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: every release's feed, a beta's too, is the app's
  `SUFeedURL`, `https://downloads.osmates.com/appcast.xml`, which is `<downloads>appcast.xml`. A beta still gets no
  cask, since one would hand out the disk image past osmates.com's gated beta page; if betas go public, Homebrew's
  convention is `osmates@beta` in the tap, with a livecheck for the `beta` channel.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the cask depends on `:tahoe`, macOS 26 or
  later, and LaunchServices refuses the app below 26.4.
- Points 8, 9, 10 and 11 are rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on
  2026-12-05: the cask's disk image is the release's on GitHub and its livecheck every build's feed, and the tap's cask
  is written from the published disk image and committed by hand. The amendments of 2026-12-01 and ADR-0216's on these
  points no longer apply.

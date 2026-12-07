---
status: accepted
date: 2026-10-27
---

# ADR-0092: User docs live in this repository, and osmates.com publishes each release's

## Context

The README holds the user guide: installing a release, using the app, and a walkthrough of every command, about 380
lines. Help > OSMates Help opens `https://osmates.com/docs` ([ADR-0087](0087-open-source-notices-and-sbom.md) point
7), and every release's notes link `https://osmates.com/docs/windows-guest-agent`
([ADR-0089](0089-windows-agent-versioning-and-signing.md) point 4). Neither page exists.

osmates.com is a repository of its own: Astro static pages and one Cloudflare Worker for the beta list, deployed by
hand. Its early-access page is live. Its Content Security Policy takes scripts and styles from the site only, and it
loads nothing from other companies.

The documentation split is: the README keeps building, testing, layout, contributing and license, and usage moves to
`osmates.com/docs`. Docs are published from a branch that each release moves to its tag, and a fix between releases
is cherry-picked onto it. The site carries docs from the first beta after this repository is public. No analytics. The
download page is unlisted, built from the public appcast, kept out of search, and says it isn't secret. English at
beta. The first sentence of `/docs` says which engine runs each system and that OSMates doesn't run or include QEMU.

The CLI uses swift-argument-parser 1.8.2, whose `--experimental-dump-help` prints the command tree, arguments, help
text and defaults as JSON (`ToolInfoV0`, serialization version 0). It names a command's default subcommand only when
that subcommand's configuration names itself, which `mcp serve`, `agents list` and `ssh-config show` did not.
`osmates mcp serve` opens its session to `osmatesd` with the first message it sends there. `server/discover`,
`tools/list`, `resources/templates/list` and `resources/read` of `osmates://guide` send none. A request whose `_meta`
names protocol version 2025-11-25 and client capabilities needs no `initialize`, and its `tools/list` says which tools
take tasks. The MCP clients' configuration files depend on the home folder, which Foundation takes from the user
record whatever `HOME` says, so only their ids and names are the same on every Mac. Numbers kept by hand drift
already: the site's `llms.txt` says 32 tools, and the toolbox has 39.

The public docs need a page of what doesn't work yet, a FAQ, known issues with their workarounds in every release's notes,
and a beta label in About, the library window and the site. Several open bugs have effects users see, and some
previously reported are fixed. The issue list is:

- listed as known issues: macOS paste timeouts, lost input during Windows sign-in, disk I/O stalls that remain
  after the NVMe reset fix ([ADR-0052](0052-nvme-resets-without-host-waits.md)), TPM-WMI events,
  incomplete Windows setup, and Windows share in-page errors, whose fix virtio-win has not released;
- in the page of what isn't there yet: replacing or ejecting an optical disc while a machine runs;
- not listed, since no user sees a fault: the fixed Windows display size, handled by resizing; missing TPM
  features, whose effect is the TPM-WMI events already listed; serial console input, since nobody types into the
  console; a network checksum mismatch and keyboard-wake failures seen in tests; slower flushes without an error;
- not listed, since fixed: NVMe resets, apart from the disk stall; Linux memory corruption and full-host-disk
  handling ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)); programs lost when the guest agent
  is slow ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)); and background machine windows taking
  keyboard input ([ADR-0074](0074-input-lifetime-and-background-windows.md));
- password expiry only if a Windows machine's account shows it, which a guest check must verify.

Of what [ADR-0090](0090-linux-machines-from-arm-disk-images.md) leaves, the console log without the kernel's
messages at a disk image's first start, and on Alpine at every start, is a known issue. The removable-media loader a
disk image needs and the 64 KiB-page kernels Apple silicon doesn't run are limits Apple sets.

AppKit's About panel shows its `ApplicationVersion` option as the version, with "Version" before it when it looks like
a number, and leaves the build out when the `Version` option is empty. It names the app with `CFBundleName` unless the
`ApplicationName` option gives one, and shows the main bundle's `Credits.rtf`. `CFBundleVersion` equals the version
([ADR-0083](0083-notarized-releases-and-sparkle-updates.md)), so the panel showed the number twice, in the library and
in machine windows, whose worker has its own About item, the `CFBundleName` `OSMatesWorker` and no `Credits.rtf`.
Apple's style guide writes "beta" in lowercase unless it is part of a name.

GitHub's `GITHUB_TOKEN` can't push commits that change GitHub Actions files, and `permissions:` can't give it the
Workflows permission. GitHub's REST reference lets a token create or update a ref with Contents write, or with Contents
and Workflows write, as it does for writing a file, where a GitHub Actions file needs Workflows. A public report has the refs
API refuse `GITHUB_TOKEN` a move of a ref across a change to `.github/workflows`, as `git push` is refused.

## Decision

1. **Guides.** `docs/guide/<page>.md` is the user documentation, one file per page, served at
   `https://osmates.com/docs/<page>`, and `index.md` at `/docs`. A page starts with its `#` title and a paragraph that
   says what it covers, which is the page's description. There is no front matter, so GitHub shows the file as the
   site does. `docs/guide/navigation.json` orders the pages in two groups, Start and Use. Links between pages are
   relative, such as `known-issues.md#...`; links to the site's other pages are absolute `https://osmates.com/...`;
   links elsewhere in the repository are relative paths. `docs/windows-guest-agent.md` moves into `docs/guide`. The
   README keeps building, testing, layout, contributing and license, and links `/docs`. The first sentence of
   `index.md` is: "OSMates runs Windows on its own engine on Apple's Hypervisor.framework, and Linux and macOS on
   Apple's Virtualization.framework; it doesn't run or include QEMU." The guides follow the public writing conventions.
2. **Reference from the build.** `make docs-reference` builds the app and runs `scripts/check/docs-reference.sh` with the
   build's `osmates`:
   - `docs/reference/cli.json`: `osmates --experimental-dump-help`, without hidden commands and arguments,
     ArgumentParser's `help` subcommand, `-h`/`--help`, and the copies of `--version` on subcommands. Default
     subcommands name themselves, so the reference has them;
   - `docs/reference/mcp.json`: stateless 2025-11-25 requests to `osmates mcp serve --profile <profile>` for each
     profile, read-only, operator and full. `server/discover` gives the instructions; then `tools/list`,
     `resources/templates/list`, and `resources/read` of `osmates://guide`. It has one entry per tool, with the
     profiles that list it and its task support, and the id and name of each client `osmates mcp clients --json`
     lists. The script fails when those differ between the caller's environment and an empty one;
   - both sorted by `jq -S`, without the server's version, so a version bump changes neither.

   `osmates mcp clients --json` prints the clients: each with whether it is installed, left out when its files can't be
   read, and each file with `~` for the home folder and its registration's profile, left out when it has none, as
   other `--json` output leaves out what is unknown. `ClientListing` in `OSMatesClients` builds both the JSON and the
   table.

   CI runs the script after the unsigned build and fails when `docs/reference` differs. `GuideTests` fails when an
   `osmates` command in a code block or a code span, with its options and the values the reference lists, a tool name
   or an `https://osmates.com` link in `docs/guide` or `docs/releases` isn't in the reference, the navigation or the
   release notes, when `agents.md` doesn't name the reference's clients, when a page has raw HTML, when a page isn't in
   the navigation once, and when a page doesn't start with its title and a paragraph. CI's guide link job checks the
   relative links and their anchors with lychee, offline. The site renders the CLI and MCP reference from these two
   files only.
3. **Requirements.** `docs/guide/requirements.md` gives the deployment target and each template's defaults and
   minimums as `MachineTemplate.catalog()` has them, in the units `osmates vm images` prints.
   `RequirementsDocumentTests` fails when a row differs, or when a guide names another macOS for the Mac.
4. **Known issues.** `docs/guide/known-issues.md` has one `##` section per issue: what happens and to which machines,
   then a paragraph that starts "Workaround:" or reads "No workaround yet.". It links only guide pages and https URLs.
   An open issue with an effect users see has a section. A pull request that fixes an issue removes its
   section, and one that finds an issue adds it. The unsigned Windows agent is one of them and links its guide.
   `docs/guide/not-yet.md` lists what OSMates doesn't do yet and the limits Apple sets, and `docs/guide/faq.md`
   answers common questions.
5. **Release notes.** Every release has `docs/releases/<version>.md`, written in its pull request: no title, and only
   the Keep a Changelog headings that apply (Added, Changed, Deprecated, Removed, Fixed, Security) as `##`.
   `scripts/release/release.sh` refuses a release without it, right after its check of the Windows agent. The notes Sparkle
   shows are that text, then "Known issues" with the sections of `known-issues.md` one level down and their links to
   guide pages made absolute, then the open-source links. A release whose notes don't link
   `https://osmates.com/docs/windows-guest-agent`, or keep a link without a scheme, stops; a unit test finds such a
   link in `docs/releases` before the tag does.
6. **The branch `site`.** The release job's `site` job runs once the release and its appcast are published, and moves
   `site` to the tag's commit through the REST refs API with `GITHUB_TOKEN` and `contents: write`. It passes when
   `site` is there already. The branch's ruleset refuses its deletion, and any move that is not a fast-forward, to
   everyone but the repository's admins, so the job's move is a fast-forward. GitHub refuses it when the move crosses a
   change to `.github/workflows`, and the ruleset refuses it when `site` holds a docs fix cherry-picked since the last
   release, which the tag's commit has from `main` as another commit. The job then fails and prints the
   `git push --force origin <tag>^{commit}:refs/heads/site` an admin runs by hand. A docs fix between releases merges
   into `main` and is cherry-picked onto `site`. Nothing else writes `site`. The branch is not called `docs`, which git
   would confuse with the folder.
7. **What the site takes.** The osmates.com repository pins a commit of `site` and its release tag, and reads
   `docs/guide`, `docs/reference` and `docs/releases` at that commit. It publishes docs only from `site` with a tag the
   public appcast has, and only while this repository is public. It serves the guides at `/docs/<page>`, the
   reference at `/docs/cli/<command path>` and `/docs/mcp/<tool>`, and the notes at `/changelog`. A relative link that
   leaves `docs/guide` becomes a link to the file on GitHub at the pinned commit. How it builds and checks that is the
   site repository's.
8. **Beta.** A build is a beta when its version's major number is 0, or when it was released on Sparkle's beta
   channel. `ReleaseStage` in `OSMatesPresentation` decides it from the bundle's `CFBundleShortVersionString` and
   `OSMatesReleaseChannel`. The release of a beta's tag, `v<version>-beta.<n>`, sets the build setting
   `OSMATES_RELEASE_CHANNEL`, empty in `Configs/Shared.xcconfig`, to `beta`, and `OSMates/Info.plist` and
   `OSMatesWorker/Info.plist` carry it as `OSMatesReleaseChannel`; `release.sh`'s `check_channel`, in `verify_app`,
   stops a release when either is missing or isn't the release's channel.
   - About OSMates, in the library and in a machine window, leaves the build number out, since it equals the version,
     and in a beta reads "Version 0.3.0 beta". The worker's panel takes `CFBundleDisplayName` as its name, carries the
     app's copyright and has no credits, which point to the library's Help menu.
   - In a beta, the library's sidebar ends with "OSMates 0.3.0 beta" and a Known Issues link, in a bar the rows
     scroll under.
   - Every build's Help menu has Known Issues after the separator, before Acknowledgments. It and the sidebar's link
     open `https://osmates.com/docs/known-issues`, as OSMates Help opens `https://osmates.com/docs`.

## Consequences

- A change to a command, an option or a tool commits `make docs-reference`'s output and keeps the guides in step, or
  CI fails. A change in behaviour updates its guide in the same pull request.
- Readers see docs change when osmates.com is deployed after a release or a cherry-pick onto `site`. Until then,
  a page new in that release isn't served, while the notes carry the known issues in full. The guides on `main`
  describe the next release.
- osmates.com has no docs until the first release after this repository is public, so OSMates Help leads nowhere
  before then. Invitations for the first release go out after the site's deploy.
- Every release needs its notes file, and every fix of a known issue edits `known-issues.md`.
- A release whose range changes `.github/workflows`, or that follows a docs fix cherry-picked onto `site`, moves `site`
  by hand, with the push the job prints.
- A release that stops before it publishes has its tag deleted before its version is tagged again.
- CI runs the unsigned build's `osmates`, which runs on Apple silicon with the linker's ad hoc signature.
- The history rewrite before the repository goes public changes every commit, so the site's pin moves after it.
- The beta label goes at 1.0.0, and comes back for a build on the beta channel.

## Alternatives

- A docs site in this repository: osmates.com already has its design, Worker and deploy, and two sites would drift.
- Docs in the osmates.com repository: the text would change apart from the behaviour it describes and from the build
  testers run.
- A hand-written reference, or generated as Markdown into the guides: hand-kept numbers drift already, and data
  leaves the presentation to the site.
- The reference from the toolbox in a unit test: the built `osmates` is what people and clients run.
- Each client's configuration files in the reference: they depend on the home folder, and moving it needs an
  environment variable Apple doesn't document.
- A docs archive per release beside the disk image: a branch can take fixes.
- `git push` from the automation: refused across GitHub Actions changes as the refs API is, and it needs a checkout.
- A GitHub App's token, or a personal access token, with Workflows write for the `site` job: a credential to make,
  keep and rotate for a move the printed push does in one command.
- Publishing the appcast only after the site's deploy: every update would wait for a deploy by hand.
- Front matter: GitHub shows it as a table above the page.
- The engine sentence on the landing page too: the landing's hero line stays, and its FAQ answers QEMU.
- "Beta" in the library window's subtitle, which sits under the selected machine's name, or in the app's name.

## Amendments

- [ADR-0092](0092-publishing-docs-with-each-release.md): The site's pages are decided with their own changes.
- [ADR-0006](0006-project-structure-and-tooling.md): `make docs-reference`, and CI checks that `docs/reference` is what the build prints and that the guides'
  links resolve; build settings: the shared setting `OSMATES_RELEASE_CHANNEL`, which `make release CHANNEL=beta` sets, and the worker's
  Info.plist file, which holds it as `OSMatesReleaseChannel`, as the app's does, since no `INFOPLIST_KEY_` setting carries
  it;
- [ADR-0047](0047-library-window-and-machine-creator.md) point 4: in a beta, the sidebar ends with "OSMates <version> beta" and a Known Issues link;
- [ADR-0048](0048-the-machine-window.md) point 3: the machine window's About OSMates shows the library's panel, named OSMates, without
  credits;
- [ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 3: the release checks `OSMatesReleaseChannel` in the app's and the worker's Info.plist; point 6, as
  [ADR-0087](0087-open-source-notices-and-sbom.md) and [ADR-0089](0089-windows-agent-versioning-and-signing.md) left it: every release has `docs/releases/<version>.md`, and its notes carry the known issues;
  point 8: `make release` passes its channel to the build as `OSMATES_RELEASE_CHANNEL`, and the release automation skips the
  version published last and moves the branch `site` to the release's tag;
- [ADR-0087](0087-open-source-notices-and-sbom.md) point 7: the Help menu has Known Issues after the separator, before Acknowledgments;
- [ADR-0089](0089-windows-agent-versioning-and-signing.md) points 4 and 5: the guide is `docs/guide/windows-guest-agent.md`, and the notes link it from the known issue about the
  unsigned agent;
- [ADR-0060](0060-stops-wait-for-windows-servicing.md)'s consequences, [ADR-0062](0062-share-reads-that-viofs-fails.md) point 3 and [ADR-0078](0078-network-start-and-readiness.md) point 12: what they say the README
  promises or lists is now in `docs/guide`, the known issues in `docs/guide/known-issues.md`.
- Point 5 is amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md): after the open-source links the notes end with "Earlier version", the
  release before on the channel and the guide's way back, except for the first release.
- Point 8 is amended by [ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md): Collect Diagnostics… and a separator sit between Known Issues and
  Acknowledgments.
- Points 2 and 7 are amended by [ADR-0130](0130-api-versioning-and-published-json-schemas.md): `make docs-reference` also writes `docs/reference/api.json` and `docs/reference/schemas/<major>/` from a
  hidden `osmates api-reference`, `mcp.json` carries each tool's `outputSchema`, and osmates.com serves `docs/reference/schemas` at
  `/schemas/`.
- Point 6 is amended in place by [ADR-0154](0154-beta-updates-and-release-announcements.md) (2026-11-05): `appcast.sh published` finds the disk image and the appcast
  in the bucket, through R2's S3 API, since osmates.com's gated routes answer 401 to the automation.
- Point 8 is amended by [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-10: `ReleaseStage` lives in `OSMatesDomain`, and a beta gives everyone the
  beta's entitlement, every feature with no account.
- Point 8 is amended by [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-11: only a build before 1.0.0 gives
  everyone the beta's entitlement. A build of the beta channel from 1.0.0 on is still a beta in About and on Sparkle's
  beta channel, and follows the editions as a release does.
- Point 8 is amended again by [ADR-0164](0164-free-pro-and-team-editions.md) on 2026-11-11: a build with the official
  app's private package follows the editions on any version and channel, so only a build without it before 1.0.0 gives
  everyone the beta's entitlement. About and Sparkle's channels still read point 8's beta.
- Point 1 is amended on 2026-11-10, when the guide was rewritten as short task pages:
  `docs/guide/navigation.json` orders the pages in six groups, "Get started", "Use machines", "Snapshots, files and
  network", "Windows, Linux and macOS", "Agents" and "Automation and help". The first sentence of `index.md` says that
  OSMates runs Windows, Linux and macOS machines on the Mac, and no longer names the engines or QEMU.
- Point 6 is amended on 2026-12-01: no GitHub Actions job makes releases or moves `site`. Once a release is
  published, its tag is pushed and `site` moved to it by hand with `git push origin v<version>^{commit}:refs/heads/site`,
  with `--force` when `site` has a docs fix cherry-picked since the last release. Nothing checks the tag's commit or skips a
  published version, and `appcast.sh` has no `published`.
- Point 1 is amended on 2026-12-02, when the guide's long pages are split into pages of one task each:
  `docs/guide/navigation.json` orders the pages in 14 groups, "Get started", "Use machines", "Disks and devices",
  "Windows", "Linux and FreeBSD", "macOS", "Files and network", "Snapshots and templates", "Agents", "Remote access",
  "Automation", "Plans and admin", "Troubleshooting", and "Reference". The paragraph after a page's title is one
  sentence, and no page's file name changes.
- Points 1, 3 and 4, the guide's checks in point 2, the guide's part of point 7 and the first consequence are superseded
  by [ADR-0214](0214-user-guide-in-its-own-repository.md) on 2026-12-02: the guide, its navigation and its images are
  in osmates/docs, which checks them against its copy of `docs/reference`. `make docs-reference` also writes
  `docs/reference/requirements.json`, and `ReferenceTests` checks `docs/releases` alone.
- Point 5 is amended by [ADR-0214](0214-user-guide-in-its-own-repository.md) on 2026-12-02: the notes take the known
  issues of osmates/docs at one commit, which the release records in `docs.json` and its tag's message.
- Point 8 is amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: every build's Help menu has Report a Problem… after Known Issues and
  before Collect Diagnostics…, which opens `https://osmates.com/docs/report-a-problem`.
- Amended by [ADR-0229](0229-public-repository-under-mit.md) on 2026-12-05: the repository is public with its history
  unchanged, so the consequence on a history rewrite no longer applies and the site's pin keeps its commit.
- Points 6 and 8 are rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: the
  release job's `site` job moves `site` after the publish, and prints the push by hand when GitHub refuses; a beta's
  tag sets the release channel. The amendment of 2026-12-01 on point 6 no longer applies.

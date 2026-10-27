# ADR-0089: The Windows guest agent carries a version resource and ships unsigned

- Status: accepted. Roadmap RL-08.
  - Amends point 3 of [ADR-0028](0028-windows-guest-agent.md): the agent carries a version resource, which the crate's
    build script compiles with llvm-mingw's `windres`.
  - Amends point 11 of [ADR-0040](0040-guest-agent-updates-itself.md) and its consequence on Defender and Smart App
    Control: releases ship the Windows agent unsigned, and a signed one ships only as the build with one signature
    added.
  - Amends point 6 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md), as
    [ADR-0087](0087-open-source-notices-and-sbom.md) left it: after `docs/releases`' text, every release's notes say
    that the Windows agent is unsigned and link to what that means.
  - Adds the step `agent-file` after `agent` to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 60
    steps in all.
  - Points 4 and 5 are amended by
    [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md):
    the guide is `docs/guide/windows-guest-agent.md`, and the notes link it from the known issue about the unsigned
    agent.
- Date: 2026-10-27
- Evidence:
  - Unit tests: `WindowsAgentSignatureTests` (synthetic PE32+ images, and a file osslsigncode 2.14 signed),
    `ReleaseNotesTests`, `WindowsSuitePlanTests.listsTheSuitesSteps`.
  - `make agent`, and `scripts/build-guest-agent.sh` in a copy of the tree in another folder, gave the same Windows
    agent with its version resource, and the same Linux agent; with `MARKETING_VERSION` 0.1.1 in the copy, another
    Windows agent whose `ProductVersion` is 0.1.1. A copy of the agent that osslsigncode signed with a throwaway
    certificate passed `scripts/check-authenticode.sh` and failed with one byte changed;
    `build-guest-agent.sh` with `OSMATES_WINDOWS_AGENT` naming it shipped it and hashed it in `GuestAgents.json`, and
    refused another signed file without writing `GuestAgents.json`.
  - To come, in the group run on a clone of the Windows suite's base: the `agent-file` step of
    `IntegrationTests.Windows`, Smart App Control's state and the diagnostic data level the answer file leaves,
    Defender's scan and the Code Integrity log after the agent updated itself, and what Windows does with the agent's
    start, install and update once Smart App Control is on, through Windows Security or, where it cannot, the testing
    page's registry procedure.

## Context

The guest agent runs in Windows as the service `OSMatesAgent` from `C:\Program Files\OSMates`, and the app replaces
it with its own build ([ADR-0028](0028-windows-guest-agent.md), [ADR-0040](0040-guest-agent-updates-itself.md)). It
had no signature and no version resource: Windows showed neither a product nor a version for it.

What Windows does with an unsigned program:

- Smart App Control runs code that Microsoft's cloud predicts to be safe, or code "signed with a certificate issued by
  a certificate authority (CA) within the Trusted Root Program"; "unknown, unsigned code" is blocked (Learn, Smart App
  Control, 2026-09-30). It checks every executable as it loads, so for the agent the service at each boot, the session
  helper ([ADR-0041](0041-programs-on-the-users-desktop.md)) and each update's `install`. "There is currently no way to
  bypass Smart App Control protection for individual apps" (Support, What is Smart App Control?).
- It starts in evaluation, which blocks nothing and by default logs nothing to the Code Integrity log. In Settings,
  On and Off are final unless the state is Evaluation (Learn, Test App Signatures with Smart App Control,
  2025-10-28), though "Recent Windows updates allow Smart App Control to be enabled without requiring a clean
  installation" (Support). After KB5127648 of 2026-10-13, "some devices might be unable to turn on Smart App Control
  in the Windows Security app if it has been turned off".
- Optional diagnostic data turned off is one of the reasons Microsoft gives for Smart App Control being off, and then
  "If you want to turn Smart App Control on, you'll need to reset this PC, or reinstall Windows, and select Send
  optional diagnostic data during the setup process" (Support). OSMates' answer file
  ([ADR-0024](0024-windows-machines.md) point 3) sets `ProtectYourPC` 3, which "Turns off Express settings", one of
  them "Send problem reports to Microsoft" (Learn, ProtectYourPC, 2017-05-02). The testing page also documents
  forcing any state through the registry from Windows RE's command prompt, "for testing purposes only".
- On "enterprise managed devices" it "switches off within 48 hours ... unless the user turns it on first", and
  `VerifiedAndReputablePolicyState` 0 under `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy` turns it off (Learn,
  Application Control for Windows, 2026-08-18). There, App Control for Business decides, and its file path rules allow
  a folder that only administrators can write (Learn, App Control policy rules and file rules, 2026-03-29).
- SmartScreen and Defender's block at first sight look only at downloads. The agent comes from the answer disc or
  through `update/write`, so neither looks at it.
- Defender found nothing in the agent after any update on the Windows 11 development machine (ADR-0040).

A certificate that Smart App Control trusts names a validated legal entity. Free code signing for open source exists
only through programmes that sign in their own name after an application: SignPath Foundation, and another programme
that wants six months of public activity. Microsoft's managed signing service takes individual developers only in the
US and Canada, on a paid subscription, and a CA's certificate in the owner's name is paid. The owner publishes OSMates
alone, uses free options only, and applies to no programme (2026-10-11).

## Decision

1. **Version resource.** The agent has a `VERSIONINFO`:
   - `ProductName` OSMates, and `ProductVersion` and `PRODUCTVERSION` from `MARKETING_VERSION` in
     `Configs/Shared.xcconfig`, the release it ships with;
   - `FileVersion` and `FILEVERSION` from the crate's version;
   - `FileDescription` "OSMates guest agent", `OriginalFilename` `osmates-agent.exe`, `InternalName` `osmates-agent`,
     `LegalCopyright` as in `LICENSE`, `CompanyName` Ngo Quoc Dat.

   `osmates-agent/build.rs` compiles `windows/osmates-agent.rc` for Windows targets only, with the `windres` of the
   llvm-mingw that `scripts/fetch-llvm-mingw.sh` pins, and links it into the executable. `windres` writes no time, so a
   commit still builds one executable (ADR-0040 point 1). A version that is not one to four dotted numbers fails the
   build. `make lint` fetches llvm-mingw, since clippy for Windows runs the build script.
2. **Unsigned.** Releases ship the Windows agent they build, unsigned. `scripts/release.sh` refuses to run with
   `OSMATES_WINDOWS_AGENT` set.
3. **What a signed agent is.** `scripts/check-authenticode.sh <unsigned> <signed>` accepts a file only if it is the
   PE32+ build with one signature added:
   - the same bytes, but for the checksum and the certificate table entry of the optional header, which the PE format
     leaves out of the Authenticode digest;
   - then fewer than 8 zero bytes, up to the table's 8-byte boundary;
   - then one `WIN_CERTIFICATE` of revision 2.0 holding PKCS #7 signed data, whose own padding is zero, to the end of
     the file, where the entry points.

   Whether the signature is good is Windows' check. When `OSMATES_WINDOWS_AGENT`, a build setting or an environment
   variable, names a file, `scripts/build-guest-agent.sh` ships it only after that check against its own build, and
   before it writes `GuestAgents.json`, so the hashes the host and the agent compare are the shipped file's (ADR-0040
   point 5).
4. **Release notes.** After `docs/releases`' text, every release's notes say that `osmates-agent.exe` is unsigned and
   that Windows blocks it with Smart App Control on unless the cloud predicts it safe, and link
   `https://osmates.com/docs/windows-guest-agent`, the site's copy of
   [`docs/guide/windows-guest-agent.md`](../guide/windows-guest-agent.md). RL-04 publishes it before the first release
   goes to anyone outside, as it does `https://osmates.com/docs` for OSMates Help (ADR-0087 point 7).
5. **The guide.** `docs/guide/windows-guest-agent.md` says, with Microsoft's sources:
   - how to see the agent's version resource and its signature status;
   - Smart App Control's three states, what each does to the agent, and that the only way to run the agent with it on
     is to turn it off in Windows Security;
   - why Microsoft says it can be off, and that with optional diagnostic data off Microsoft names a reset or a
     reinstall to turn it on;
   - what Defender looks at, where to report a false positive, and a path exclusion of `C:\Program Files\OSMates` for
     whoever wants one;
   - in a domain or with Intune: the registry value that turns Smart App Control off, an App Control file path rule
     for `%OSDRIVE%\Program Files\OSMates\*` merged into the policy or put in a supplemental one, deployed through
     Intune or Group Policy, and Defender exclusions through either;
   - how to remove the agent.
6. **Updates.** ADR-0040 holds: the agent checks the SHA-256, not the signature, and Windows checks signatures where
   its policy asks.
7. **Never.** OSMates does not change Smart App Control, add a Defender exclusion or an App Control policy, put a
   certificate or root of its own in a guest, or check signatures in the agent.
8. **The Windows suite.** The step `agent-file`, after `agent`, reads the installed agent:
   - its version resource is OSMates, the app's `CFBundleShortVersionString`, the version `GuestAgents.json` gives the
     Windows agent, `osmates-agent.exe` and Ngo Quoc Dat;
   - its SHA-256 is the file `GuestAgents.json` names;
   - `Get-AuthenticodeSignature` gives `NotSigned`, or, with `OSMATES_WINDOWS_AGENT_PUBLISHER`, `Valid` with that
     publisher, a timestamp and a chain built for code signing;
   - Defender's custom scan of it finds nothing, and the Code Integrity log has no enforced block (3077) of it;
   - the step's note is Smart App Control's state.

Not chosen:

- Signing through a free programme now: each needs an application, which the owner does not make, and a public
  repository and a release first.
- Microsoft's managed signing service, or a CA's certificate in the owner's name: paid, and the service takes no
  individual outside the US and Canada.
- A certificate of OSMates' own, trusted in each guest: Smart App Control considers only trusted providers, and a root
  in the guest's store would trust OSMates for everything the guest checks.
- A hash rule or a file name rule in the guide's App Control policy: the hash changes with every release, and the
  original file name is a string anyone can set.
- Left out by the owner's scope for this ADR, with signing: a workflow that sends the agent to a signing service, and
  a release download of the agent.
- Left out with it: an audit-mode App Control policy in the test guest (`OSMATES_SAC_AUDIT_POLICY`, event 3076 with
  `TotalSignatureCount` 0), and the spike S7 report with its clone forced into enforcement. The `agent-file` step's
  count of event 3077 and the group run's checks with Smart App Control on take their place.

## Consequences

- With Smart App Control on, Windows does not run the agent unless the cloud predicts it safe, and every release is a
  new file. OSMates then has no agent in that machine: no commands, copies, controls or updates through it, while the
  window, the display and the power button still work. The person turns Smart App Control off to use the agent there;
  OSMates never does.
- If `ProtectYourPC` 3 leaves optional diagnostic data off, Smart App Control is off in every Windows that OSMates
  installs, and Microsoft names only a reset or a reinstall to turn it on there. This ADR leaves the answer file as it
  is; changing it is the owner's decision.
- Windows guests get a new agent with every change of `MARKETING_VERSION`, and update to it once (ADR-0040).
- `make lint` and every Windows build need llvm-mingw's `windres`.
- A release that ships a signed agent has to change `scripts/release.sh` and its notes; the check and the build
  script already take one.
- Recorded and not acted on: should the owner ever sign through a free programme, SignPath Foundation comes first,
  since it signs builds of the project's own GitHub workflow with a certificate per project under GlobalSign Code
  Signing Root R45, in Microsoft's program, approved by hand for each release; the other programme only if SignPath
  declines. Windows would then name SignPath Foundation, not the owner, as the agent's publisher: no free route shows
  the owner's name.
- Development builds are unsigned too, so Windows test machines keep Smart App Control in evaluation or off.

---
status: proposed
date: 2026-10-31
---

# ADR-0115: A Windows ISO is read before its copy, and Windows installs the edition, language, region, keyboards and time zone chosen

## Context

[ADR-0024](0024-windows-machines.md) installs Windows 11 Pro in US English at UTC, whatever the ISO holds and wherever
the person is. osmatesd learns only a handed ISO's name and size. Since
[ADR-0104](0104-shared-errors-and-recovery-actions.md), a wrong ISO is refused only after its
copy of several gigabytes.

What Microsoft's media holds:

- Windows 11 for Arm64 comes as one ISO per language, 38 of them: "a multi-edition ISO which uses your product key to
  unlock the correct edition". The English one, build 26300.9457, is an ISO 9660 bridge plus a UDF 2.01 file system on
  one physical partition. Its `sources/install.wim` is 7.6 GB in 8 extents. The WIM's header and image list follow
  Microsoft's WIM white paper: the list is an uncompressed UTF-16 XML resource that gives each image's index, edition
  ID, architecture (12 for Arm64), build and languages. It holds Home, Home Single Language and Pro, in en-US.
  Enterprise comes through the Microsoft 365 admin center.
- The Evaluation Center offers Windows 11 Enterprise evaluation for x64 only.

What Setup and Windows take:

- `UserData/ProductKey/Key` chooses the edition and does not activate. `MetaData` selects an image by index, name or
  description, and a key must still be given. Shell-Setup's `ProductKey` activates.
- Microsoft publishes KMS client setup keys for Pro, Pro for Workstations, Pro Education, Education and Enterprise,
  and their N and G editions; there are none for Home or an evaluation. These keys install an edition and do not
  activate it without a KMS host.
- Microsoft documents edition upgrades through `changepk.exe`, or `slmgr.vbs` with a KMS client setup key: Pro to Pro
  for Workstations, Pro Education and Enterprise without a restart, and Pro to Education with one. The target
  editions' packages are staged in the image, and `DISM /Online /Get-TargetEditions` lists them.
- `InputLocale` takes `LANGID:KLID` pairs, the first being the default keyboard; any input language goes with any
  layout. `UserLocale` takes a language-region tag. [MS-LCID] lists Windows' locale tags, 581 of them with a region,
  some with LCID 0x1000 such as en-DE and en-001. `TimeZone` takes a Windows time zone ID.

What the Mac gives:

- Foundation's Windows locale codes, which call en_DE and en_VN both the neutral 0x0009, though Windows has en-DE and
  lacks en-VN.
- IANA time zones, which CLDR's `windowsZones` and its aliases map to Windows IDs. ICU's own mapping is not public on
  macOS.
- The enabled keyboard layouts from Text Input Sources, one of which is always the most recently used ASCII-capable
  layout.

What changes once Windows follows the Mac:

- OSMates types text and the password as US keystrokes. On a French layout these are other characters, and the
  sign-in fails. Which layout a Windows screen uses can be read only from inside Windows: Microsoft documents the
  foreground thread's layout and each account's default input language, but not which one the sign-in screen uses,
  and loading a layout from a service affects either the whole system or nothing. A pending dead key is stored in
  the keyboard layout, and `ToUnicodeEx` changes that state unless told not to.
- The engines hold a run's modifiers around its keys, lift only what they pressed, and lift it when a request fails.
  Raw key transitions get none of that, and the runner books them per caller.
- Agents' key names are US positions, while the computer-use names they come from mean letters, and Windows'
  shortcuts follow the virtual key: on AZERTY, an agent's Ctrl+A would press Ctrl+Q.
- A new machine's clock holds local time in the zone the answer file installs
  ([ADR-0065](0065-windows-clock-keeps-local-time.md)), so it starts at that zone's offset rather than UTC.
- A first keyboard that cannot type ASCII would leave the sign-in screen unable to take an ASCII password.

`IntegrationTests.Library.readsMicrosoftsWindowsISO` is the canary for [ADR-0002](0002-public-apis-only.md).

## Decision

1. **Reading the ISO.** osmatesd's third child, `osmatesd --read-windows-media`, takes the handed descriptor as its
   standard input and reads it with `pread` only: never a path, a mount or another tool. It reads UDF as ECMA-167 and
   OSTA UDF 1.02 to 2.01 define it, on one physical partition; then `sources/install.wim` or `install.esd`, without
   case; then the WIM header and its image list. It prints one line and ends, so a fault there fails one inspection or
   creation, and osmatesd's decoder checks that line again. Every size and count is bounded, arithmetic reports
   overflow, a list with a DTD is refused, and both parsers have fuzz targets. No text from the ISO reaches a surface:
   editions are named from their edition ID, only IDs of plain letters, digits and hyphens are kept, and a language
   tag is kept only as [MS-LCID] spells it, so an image with no listed language installs nothing. osmatesd's decoder
   takes from the child only the reasons the reader finds, none of which carries text. The ISO is read in `inspectInstallationFile` for the creator, and again when a creation begins, for every
   client, before anything is recorded or copied. A file handed again on resume is read again, and the recorded edition
   is found again by its edition ID.
2. **What installs.** A client image for Arm64 of build 26100 or later, of an edition OSMates names. Media with none is
   refused with the fix: not a UDF image, or one OSMates cannot read; no `install.wim` or `install.esd`; a split
   image; an image list OSMates cannot read; Windows for x64 (named, with Microsoft's Arm64 page, and Enterprise
   evaluation named as x64 only); an older build (named, with 26100); or no client edition. A file handed again on
   resume without the recorded edition in its language is refused as a wrong copy is. The checks on the copy stay.
3. **Editions.** An edition the ISO holds installs from its own image, by `/IMAGE/INDEX`, with Microsoft's setup key
   for it. An edition the ISO lacks installs from an image it holds when Microsoft's edition upgrade table lists the
   upgrade, Microsoft publishes the edition's setup key, and the measured `Get-TargetEditions` result listed it for that image's
   edition on Arm64 (recorded above): from Pro to Pro for Workstations, Pro Education, Education and Enterprise. Windows
   installs Pro, and its first logon runs `changepk.exe /ProductKey` with the edition's setup key, last before the
   shutdown that ends Setup; measurements showed it returning in seconds without a network, a restart or a window. Only
   Pro's targets were measured, so an image of Pro N installs as itself and reaches no N edition. Home and Home Single
   Language install only with the person's product key. Pro is the default. A person's key goes in `UserData` and in
   Shell-Setup's `ProductKey`, and activates Windows once it is online. It is taken only for an edition whose image the
   ISO holds, and the Keychain holds it until the machine joins the library; the CLI reads it from standard input.
   OSMates runs no activation: it sets no KMS host, never rearms, never runs `slmgr /ato`, calls no method of
   SoftwareLicensingService or SoftwareLicensingProduct, and has no agent method or MCP tool for it. The only key it
   installs after Setup is Microsoft's published KMS client setup key for an edition chosen at creation, in the first
   logon's edition upgrade, which activates nothing.
4. **Language and region.** The display language is one the image holds: its default, unless another is named.
   Another language needs Microsoft's ISO in that language. The language for non-Unicode programs follows the display
   language. Region formats are [MS-LCID]'s tags with a region: the Mac's locale when it is one of them, else the Mac
   region's main language, else the display language's likely region; the creator says which.
5. **Keyboards.** The Mac's enabled keyboard layouts map to Windows keyboard identifiers through a table of Apple's
   layouts, then through a layout's language to Microsoft's default input profile. The most recently used
   ASCII-capable layout comes first, and every keyboard sits under the display language. A list the person gives keeps
   its order, except that US goes first when the first keyboard cannot type ASCII, because Windows' sign-in screen
   starts with the first keyboard. A given entry is a keyboard identifier, a `LANGID:KLID` pair whose LANGID is an
   [MS-LCID] locale's, or a bare language such as `fr` for its default keyboard; a tag with a region is refused,
   because a region's keyboard can differ from its language's. A Latin layout that lacks an ASCII letter or digit on a
   key of its own counts as one that cannot type ASCII. Machines an agent makes default to US, as they default to no
   clipboard.
6. **Time zone.** The Mac's IANA zone maps through CLDR's aliases and `windowsZones` to a Windows ID, or to UTC when
   CLDR has none. The table is generated from CLDR files kept unchanged in `ThirdParty/cldr`. The answer file sets the
   zone in specialize and oobeSystem. The new machine's `clock` starts at the zone's offset at staging time, daylight
   saving included, and ADR-0065 keeps it from there.
7. **Defaults are recorded.** osmatesd resolves every default once, when a creation begins, from the person's
   session. It records the result in the creation and then in the machine's configuration, so a resume installs the
   same and `vm info` and the worker know what Windows was installed with. The suite's base pins Pro, the ISO's
   language, en-US, the US keyboard and UTC.
8. **Typing on the guest's layout.** The Windows agent's `keyboard/layout` reports the layout that typed keys go
   through now: the foreground window's on the user's desktop, read through the session helper; the user's default
   input language on a locked session; LocalSystem's at the sign-in screen. For each main-block key it gives the
   virtual key and, alone, with Shift, with AltGr and with both, the character or the dead key, from `ToUnicodeEx`
   with the flag that leaves the layout's state alone. It computes a layout's map once and caches it, loads no layout,
   and never makes the stateful call. The worker asks before it takes the input turn, longer for its own sign-in, and
   maps all text before the first key: one key per character, or, for a printable ASCII character only, a dead key
   then Space; AltGr is
   Left Control with Right Alt. Each text becomes one engine action of runs whose modifier keys the engine holds,
   lifts on failure, and never takes from another caller; the 30 s bound is checked on it. Letters that need a dead
   key and a base are not typed. When the guest cannot tell its layout, the worker types on US only if the guest was
   installed with US; otherwise nothing is typed. Linux and macOS machines type on US, as before. `auto` in `vm type`
   and `type_text` pastes what the layout cannot type.
9. **Shortcuts.** On a Windows machine whose layout the worker knows, a letter or digit key that an agent or client
   presses with Control, Alt or the Windows key goes to the key with that letter on the guest's layout. Other keys stay
   positions, and the window's keys stay the person's.
10. **Clients.** The creator links Microsoft's Arm64 page, takes an ISO dropped on its installation file row, and
    shows the ISO's build, editions and language, or why it is refused. A Windows section holds the edition and product
    key, language, region, keyboard and time zone, each starting at the Mac's. `vm create` takes `--edition`,
    `--product-key-stdin`, `--language`, `--region`, `--keyboard` and `--time-zone`, and `vm_create` the same fields.

## Consequences

- A person gets the edition and language their ISO holds or reaches, in their region, keyboards and time zone,
  without answering Setup. Windows is not activated unless they gave a product key and the machine is online.
- A wrong ISO is refused in about a second, before any copy, in the app, the CLI and MCP.
- Home needs the person's product key. Enterprise evaluation waits for Arm64 media from Microsoft. For an edition
  reached by an upgrade, the person enters their key in Settings > System > Activation. Upgrade editions are the ones
  measured on build 26300; another build that stages fewer leaves Windows on Pro, which `vm info` shows beside the
  edition chosen.
- A product key for a different edition than the one chosen stops Setup at its product key page; the creation waits
  until it is deleted or its install time runs out.
- Which layout the sign-in screen types with is measured, not documented. If a screen's answer proves wrong, that
  screen answers that it cannot tell, and a machine installed with a keyboard other than US refuses to type there
  until a helper on that desktop can read the layout.
- Characters that need a dead key, such as ê on French or ´ on German, are pasted, not typed: some layouts compose a
  dead key and Space into another character than the one the dead key shows, and OSMates never types a guess. A
  printable ASCII character still types as its dead key then Space, which composes it on Microsoft's layouts; the
  guest suite's `typing-layouts` step checks every one on French and German.
- The layout is read once per request: a Win+Space earlier in the same request, or a click into a window with another
  layout when Windows keeps one per window, types the text on the old layout.
- Key names other than letter and digit shortcuts stay positions on a US keyboard.
- CLDR follows Windows' time zones with a delay; a zone Windows adds later maps to UTC until `ThirdParty/cldr` is
  updated.
- A base made before this answer file is stale for the suite.

## Alternatives

- Reading the ISO in osmatesd itself: a fault in a parser of a handed file would take osmatesd's requests and jobs
  with it, and disk images are already read in a child.
- Mounting the ISO before the copy: a mount needs a path, which macOS checks against Downloads, and has the kernel
  parse an untrusted image before OSMates has checked it. The copy is still mounted after the copy, from the staging
  bundle.
- wimlib or DISM: the image list is plain XML in a documented header; nothing needs decompressing.
- Showing an image's name from the ISO: it is text from a handed file, and the edition ID names the edition.
- Default keys for Home from third-party pages, or Home or an evaluation edition without a key: Microsoft publishes no
  such keys and says to give one.
- Only the editions the ISO holds: Microsoft's ISO for Arm64 has no Education image, and Microsoft's documented upgrade
  reaches Education from Pro.
- `slmgr.vbs /ipk` for the upgrade: `changepk.exe` worked in the initial checks, and is the tool Microsoft's table names first.
- A person's key for an edition reached by an upgrade: the upgrade is measured only with Microsoft's setup keys, and a
  key for another edition would leave Windows on Pro without a word. Settings > Activation takes it once Windows runs.
- Adding a display language after Setup with `Install-Language`: it needs Windows Update, the first logon has no
  network, and Home Single Language refuses it.
- A choice of language for non-Unicode programs: OOBE asks none, and Windows Settings changes it.
- Foundation's Windows locale codes for the region: they cannot tell a locale Windows has from one it lacks.
- Only the Mac's current keyboard layout: if that is Russian at the moment of creation, Windows would have no Latin
  keyboard.
- Carrying over the Mac's input methods: Windows adds them in Settings.
- Loading a layout in the agent to read it, or reading the Preload registry key: from Windows 8 a load affects the whole
  system or nothing, and the registry keys are not documented.
- Reading what each dead key composes: it takes the stateful `ToUnicodeEx` call, which could consume a dead key the
  person left pending in the layout.
- Turning text into raw key presses and releases: a failure part way would leave Shift or AltGr down, and a typed
  capital would end another caller's Shift.
- Caching the map in the worker: Win+Space changes the layout at any moment.
- Having the agent type the text itself: the host's keyboard is the only keyboard at the sign-in screen, and the
  password would cross the agent's channel.
- ICU's Windows zone mapping: macOS's SDK does not publish it.

## Amendments

- Point 5 of [ADR-0011](0011-display-capture-and-input.md), point 4 of
  [ADR-0035](0035-frames-events-and-input.md), point 4 of [ADR-0036](0036-mcp-surface.md) and points 8 and 9
  of [ADR-0066](0066-keys-at-a-measured-pace.md): text is typed on the guest's keyboard layout as one engine
  action, the worker checks the bound on it, and `auto` pastes what that layout cannot type.

- Point 3 of [ADR-0024](0024-windows-machines.md) and its consequence "Only US English and Windows 11 Pro for
  now".

- [ADR-0032](0032-agent-protocol-2.md): adds `keyboard/layout`.

- Point 2 of [ADR-0034](0034-signing-in.md): the password is typed on the guest's layout.

- Point 11 of [ADR-0047](0047-library-window-and-machine-creator.md): a Windows ISO is read through its
  descriptor before anything is recorded or copied; the creator links Microsoft's page and takes a file
  dropped on its row.

- Point 4 of [ADR-0054](0054-keyboard-shortcuts-and-layouts.md): on Windows, agents' and clients' letter and
  digit keys held with Control, Alt or the Windows key go to the key with that letter on the guest's layout.

- Points 1 and 3 of [ADR-0055](0055-windows-suite-on-a-base-install.md): new steps `typing-layouts` and
  `install-choices`, 70 in all; the base pins its choices.

- Decision 3 of [ADR-0065](0065-windows-clock-keeps-local-time.md): a new machine's clock starts at the chosen
  zone's offset.

- Point 7 of [ADR-0090](0090-linux-machines-from-arm-disk-images.md): osmatesd's executable has a third
  child, `--read-windows-media`.

- [ADR-0102](0102-guest-content-is-marked-and-bounded.md): the `tools/list` sizes and
  digests in its evidence are those after this ADR.

- Point 7 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): new targets `udf` and
  `wim-image-list` for images handed over.

- Point 12 of [ADR-0104](0104-shared-errors-and-recovery-actions.md): The Windows
  media reader's reasons join `WindowsMediaProblem`, and a refusal before the copy names no creation.

- Amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): the reader child
  starts through the runner `ImageChild` with posix_spawn, as the import's child does.

- Point 10 is amended by
  [ADR-0122](0122-file-opening-selects-machine-creator.md): the
  file row takes a file of its form's kind and refuses another under the row, and the reading decides whether
  an ISO opened with OSMates or dropped on it opens the Windows form.

- Points 5, 7, 8 and 10 are amended by
  [ADR-0125](0125-macos-creation-applies-regional-settings.md): the
  Mac's layouts are Apple's alone, at most 8 (point 5); the request's language, region, keyboards and time
  zone move to `LocaleChoices`, which macOS shares, and Windows takes one language of it (points 7 and 10);
  macOS machines type on their own layout too (point 8).

- Point 8 is amended on 2026-11-06: at the sign-in screen `keyboard/layout` is read by the login screen's
  helper of [ADR-0145](0145-windows-login-waits-for-password-focus.md)
  on the Winlogon desktop, where LogonUI's layouts are loaded: LogonUI's foreground layout, or LocalSystem's
  default input language there, answered as `system`. The service in session 0 has layouts of its own, and a
  machine installed with only the French keyboard refused to type its sign-in during integration checks.

- Point 5 is amended on 2026-11-09: at the first user's logon Windows adds the region's default input profile
  beside `InputLocale`'s (Microsoft's "Default input profiles (input locales) in Windows"), en-GB with the German
  keyboard for en-DE, and no International-Core setting stops it. The first logon sets the account's language
  list with `Set-WinUserLanguageList`, Microsoft's way for a running installation: the display language first,
  then each other input language of the keyboards, each with its chosen keyboards alone, and
  `Set-WinDefaultInputMethodOverride` when grouping the keyboards by language puts another keyboard ahead of
  the first chosen one. The answer disc changes with it, so a Windows test base made before it is stale.

- Points 5 and 8 are amended by [ADR-0165](0165-linux-creation-sets-locale-time-zone-and-keyboard.md) on
  2026-11-10: a Linux machine's layouts go through point 5's mapping to Windows keyboards, then one table to
  xkeyboard-config's layouts. A Linux machine types only on `us` alone, refuses text on another layout before the
  first key, and `auto` pastes it.

- Points 4 and 5 are amended on 2026-11-11: `Set-WinUserLanguageList` at the first logon sets the account's
  format to the display language's. A guest check on build 26300 read `LocaleName` en-US and `Get-Culture` en-US
  for region en-DE after it, where a check before the list read `LocaleName` en-DE from `UserLocale`, so en-DE's
  locale without an LCID is not the cause. The first logon then runs `Set-Culture` with the region,
  `Set-WinHomeLocation` with .NET's `RegionInfo` GeoId of it, and
  `Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true`, so the sign-in screen and new
  accounts take the account's format, location and keyboards. The answer disc changes with it, so a Windows test
  base made before it is stale.

- Points 1 and 2 are amended by [ADR-0207](0207-windows-server-and-freebsd-on-the-engine.md) on 2026-11-13: the
  reader keeps `Server Core`, Windows Server's installation type with a space, and media whose images are all
  Windows Server's is refused as Windows Server before the processor, build and edition checks.

Tests: `IntegrationTests.Windows`, `IntegrationTests.Library`, `InstallUITests.testDropsAnISOOnTheFileRow`, `UDFVolumeTests`, `WindowsImageFileTests`, `WindowsEditionTests`, `WindowsSetupTests`, `WindowsKeyboardsTests`, `WindowsLocalesTests`, `WindowsTimeZonesTests`, `GuestKeyboardLayoutTests`, `WindowsAnswerFileTests`, `InputTests`, `MachineRequestValidationTests`, `AuditDetailTests`, `WindowsMediaReaderTests`, `MachineLibraryTests`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerTests.typesTextAsOneActionOfRunsOnTheGuestsLayout`, `VirtualMachineRunnerTests.aCapitalLeavesAnotherCallersShiftHeld`, `VirtualMachineRunnerTests.shortcutsFollowTheGuestsLetters`, `VirtualMachineRunnerTests.withoutAMapOnlyUSTypes`, `VirtualMachineRunnerTests.aSlowAgentGivesAClientNoMapAndSigningInAMap`, `VirtualMachineRunnerTests.mappedTextOverThirtySecondsIsRefusedBeforeAnyKey`, `VirtualMachineRunnerTests.aLinuxGuestWithoutAnAnswerTypesOnUS`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorTests.refusesAClientsKeystrokes`, `VirtualMachineSupervisorTests.checksALinuxGuestsTextAgainstUSBeforeTheWorker`, `VirtualMachineSupervisorTests.signingInPassesTheWorkersRefusalOnWithAWayOut`, `ExplanationTextTests`, `GuestAgentClientTests`, `GuestAgentClientTests.readsTheGuestsLayout`, `GuestAgentClientTests.dropsEntriesAndKeepsAtMost256`, `GuestAgentClientTests.refusesALayoutThatIsNotEightHexDigits`, `GuestAgentClientTests.refusesAMapWhoseSpaceTypesNoSpace`, `USBInputTests`, `USBInputTests.holdsAltGrAsLeftControlThenRightOption`, `USBInputTests.leavesAShiftItDidNotPress`, `USBInputTests.aFailedRunLetsUpWhatItPressed`, `MachineCreatorModelTests`, `MachineCreatorModelTests.fillsTheChoicesFromTheISOAndTheMac`, `MachineCreatorModelTests.homeNeedsAKeyAndAnUpgradeTakesNone`, `MachineCreatorModelTests.showsARefusalUnderTheFileRow`, `MachineCreatorModelTests.aDroppedFileIsReadAsAChosenOne`, `VirtualMachineToolboxCreationTests`, `VirtualMachineToolboxCreationTests.vmCreateTakesWindowsChoices`, `VirtualMachineToolboxCreationTests.vmCreateRefusesAProductKeyForAnUpgrade`, `MCPStaticSurfaceTests.toolsListFitsItsBudget`, `IntegrationTests.Library.refusesWindowsMediaItCannotInstall`, `IntegrationTests.Library.readsMicrosoftsWindowsISO`, `InstallUITests`, `WindowsAnswerFileTests.setsTheRegionsFormatAfterTheLanguageList`.

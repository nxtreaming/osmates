---
status: proposed
date: 2026-10-31
---

# ADR-0125: A new macOS machine takes its language, region, time zone and keyboard in its set-up

## Context

- `VZMacGuestProvisioningOptions` holds a full name, a user name, a password, automatic login and Remote Login.
  macOS reads them at the first boot after the restore. They set no language, region, time zone or keyboard. A
  provisioned guest's first login is English, and its measured clock ran at UTC-7, Apple's default zone.
- The machine's window sends the person's keys by position (ADR-0054 points 4 and 9), so the guest's layout decides
  what they type. OSMates typed agents' text on macOS as U.S. keystrokes, and sent their shortcuts and its paste
  shortcut by position. Until now every macOS guest kept provisioning's U.S. or ABC, so positions and letters agreed.
- An account OSMates makes is an administrator, so an agent that changes the time zone through it needs exec_admin
  (ADR-0077). People asked for the layout at install, for typing that follows the layout, and for agents that do not
  need admin for the zone.
- What macOS documents:
  - `systemsetup -settimezone` in systemsetup(8), for admins, and `-listtimezones`;
  - `languagesetup -langspec`, which sets the language Setup Assistant chooses and the login window shows
    (languagesetup(1), root). Its help names "English" or "ko" as forms; regional variants are undocumented;
  - Text Input Source Services to enable, select and disable input sources, the current layout, and each layout's
    `uchr` data, also for layouts that are installed but not enabled;
  - `UCKeyTranslate`, which turns a key code, modifiers and keyboard type into characters through that data;
  - CFPreferences, CFTimeZone, and the readers `CFLocaleCopyPreferredLanguages` and `CFLocaleCopyCurrent`.
- No documented API or tool sets an account's preferred languages or region. Apple's retired Locale Concepts names
  AppleLanguages and AppleLocale as the keys to read them, and the Internationalization guide passes them as launch
  arguments. In 2022 Apple DTS called AppleLanguages "an implementation detail, not something that's considered API",
  and an app's language "the preserve of the user". A configuration profile or MDM needs a person or a registration
  (ADR-0080).
- Apple's layouts ship with macOS. On this Mac (macOS 27.0.1, keyboard type 106, ANSI), 264 layouts are installed,
  each with `uchr` data. On French the A position gives q, also with Command. On Dvorak the V position gives k, and
  the period position gives v. Dvorak - QWERTY ⌘ gives v at the V position with Command, and Russian gives Latin
  letters with Command. On German and French, ^, ` and ~ come only from a dead key and Space.
- The login window has no user session, so nothing of OSMates runs there to read its layout. Apple lets the person
  change it with Language & Region's Apply to Login Window and the login window's own Input menu. Machines sign in
  automatically at start, so the login window shows only after a logout.
- The set-up had a list of guest steps, run before it quit Terminal and closed Finder's window with cmd+q and cmd+w
  (ADR-0080 points 9 and 10). Those are key positions.
- A program the root agent runs as the account gets setuid in the system's launchd domain. The account's cfprefsd
  and text input server live in its own session, where the session helper runs (ADR-0081).
- Windows locale support reads the Mac's locale for Windows (`HostLocale`, `HostLocaleSource`, `SystemHostLocale`),
  maps Windows text to `.keystrokes` runs, and refuses with `notTypeable`. Linux locale support will read the same for Linux.
- A reader reported on 2026-06-14, during the 27 betas, that provisioning fails when the user name is
  the Mac's. On this Mac, six creations named the account after the Mac's user, and each signed in.
- Still to measure in a guest, before this ADR is accepted: provisioning's zone, AppleLanguages, AppleLocale and
  input source; systemsetup's zone list against the Mac's; the forms languagesetup takes; persistence across a
  restart; the guest's keyboard type and kind; locale/get's round trip.

## Decision

1. **The Mac's reading.** `HostLocale` (Domain) holds the Mac's preferred languages, its locale's language, script
   and region, its time zone's IANA ID and its enabled Apple keyboard layouts (`com.apple.keylayout.*`) with their
   names. The most recently used ASCII-capable layout comes first, then TIS order, at most 8, with ABC when none is
   left. Input methods and other vendors' layouts stay out, for Windows too.
   - The async port `HostLocaleSource` also gives the Mac's installed Apple layouts and a layout's key map for a
     keyboard type. `SystemHostLocale` makes every TIS and `UCKeyTranslate` call on the main actor, in the app, the
     worker and `osmatesd`, whose `dispatchMain` serves the main queue. The installed list is read once per process.
     A guest names the layout and keyboard type, so a key map is read only for an Apple layout the Mac has installed,
     and only the last 8 are kept.
   - Requests carry `LocaleChoices`: languages, region, keyboards and time zone, each optional, nil meaning the Mac's.
     Windows and macOS read it in their own terms; Windows takes one display language. `WindowsChoices` keeps the
     edition. The command line takes `--language`, `--region`, `--keyboard` and `--time-zone`, and MCP `language`,
     `region`, `keyboard` and `time_zone`, for both. Linux refuses them until Linux locale setup is supported.
2. **Values.** A macOS machine gets:
   - languages: 1 to 16 BCP 47 tags whose language ISO 639 lists, the first being the UI's;
   - a region: a code `Locale.Region` lists, such as GB or 150, or a locale whose region counts, such as en_GB;
   - a time zone the Mac knows;
   - 1 to 8 Apple keyboard layouts the Mac has, by ID or the part after `com.apple.keylayout.`, the first selected.
     ABC is added when none types Latin letters, within the 8: given layouts are then at most 7, and the Mac's give
     up their last. An input method or another vendor's layout is refused, naming it.

   Its locale is Foundation's identifier for the first language's code and script with the region, in ICU's form, as
   macOS composes AppleLocale: en_GB for en-US in GB. Left out, each value is the Mac's, except that a machine an
   agent makes gets U.S. alone. `osmatesd` resolves the values once, when the creation begins, and keeps them in
   `creation.json` beside the request as given, so a Resume does not follow a Mac that moved. A given value with an
   IPSW older than macOS 27 is refused once the copy gives the version; resolved defaults are then dropped, and Setup
   Assistant asks. The machine keeps what its set-up set in `ImageSource.macOSLocale`, and the worker gets the
   layouts the guest took as `VirtualMachineSpec.guestKeyboards`, which Windows fills with the keyboard it was
   installed with.
3. **In the guest.** One guest step of the set-up, "Setting the language, region, time zone and keyboard", sends
   `locale/set`:
   - root lists `systemsetup -listtimezones` and, when the zone is there, runs `systemsetup -settimezone` and reads
     the zone back through `CFTimeZoneResetSystem` and `CFTimeZoneCopySystem`, every 250 ms for up to 10 seconds while
     it reads another; another zone then fails the step with it. On 27.2 systemsetup can
     return before `/etc/localtime` is linked again, and without the link CoreFoundation reads GMT, so every fresh
     creation checked failed this step with one read;
   - root runs `languagesetup -langspec` with the language macOS shows its menus in for the account's languages, as
     `Bundle.preferredLocalizations` resolves them over `Locale.Language.systemLanguages`: es-MX gives es-419. It
     reads the system's AppleLanguages back: a bare code takes any form of it, a tag with a region or script needs
     each of its subtags. A form it does not take is left;
   - in the account's session, `osmates-agent session locale --set`, a child of the session helper, checks each layout
     against the installed ones, writes AppleLanguages and AppleLocale with CFPreferences in the account's global
     domain and synchronizes, enables each layout it has with TIS, selects the first, disables the other enabled
     layouts and turns its run loop once.

   Every tool runs with argv, no shell, within a limit, and the worker waits 4 minutes for the answer, past the
   agent's own 214 seconds. A value the guest lacks is left as provisioning set it and named in the answer; the
   worker logs and hands to `osmatesd` (`reportSetUp`) only what equals a value it sent, and `osmatesd` writes that
   into the staged machine, so the machine says what its set-up did not set. A Resume sends the same values and
   converges. No HIToolbox preference is written by hand, and no /etc/localtime link is made by hand. The login
   window's keyboard, input methods and format overrides are left to the person.
4. **Agent methods.** `locale/set` and `locale/get` on macOS; other systems answer -32007. The account's part runs in
   `osmates-agent session locale`, a child the helper starts per call off its connection's thread, with a 10 second
   limit. It loads HIToolbox with `dlopen`, as the helper loads AX, prints one line and exits, so no long-lived
   process holds cached TIS or preference values. `locale/get` reports the zone, and with a user signed in:
   - the languages, at most 16, and locale through the documented readers;
   - the input source and its kind: layout, inputMethod or inputMode;
   - the layout keys go through, also under an input method;
   - the keyboard type (`LMGetKbdType`) and kind (`KBGetLayoutType`).

   When the helper or its child fails, it reports the zone and the user alone, which the host does not take for the
   login window.
5. **Place.** The set-up reports Finishing, quits Terminal and closes Finder's window. It then runs the guest steps
   with the agent the runner holds then, and gives Finder its 20 seconds before the flush and `power/off`. A Resume
   whose agent answers at the start asks `locale/get` and maps those two keys through the guest's layout, or presses
   neither, ends Terminal through the agent and logs that Finder's window may come back.
6. **What is said.** vm info, vm_info and the machine's detail show the guest's time zone, the signed-in account's
   languages and region, and its keyboard: under an input method that OSMates pastes, on a layout this Mac lacks that
   OSMates pastes. They are read when asked, one `locale/get` within 2 seconds of its own, under the observe scope. A
   macOS machine made this way also shows what its set-up chose and what the guest did not take, from its
   configuration. The guest's strings are bounded, kept the guest's and marked as such, in a typing refusal too; only
   a wrong type, more than 16 languages, a string past its bound (35 bytes a language, 64 the locale and zone, 128 an
   ID), a keyboard type outside 0 to 255, a user that is no account name or more than 8 layouts not set closes the
   connection.
7. **Typing.** Before text, a letter or digit with Command or Control, or the paste shortcut, takes the input turn on a
   macOS machine outside its set-up, the runner asks `locale/get`: 2 seconds, or 15 while the agent connects for
   OSMates' own sign-in. `osmatesd` still checks macOS text against U.S. up front, and bounds the answer by the most
   a request types plus the wait.
   - On a layout the Mac has, it builds the key map from the Mac's copy with `UCKeyTranslate` for the guest's keyboard
     type and types each character with the fewest of Shift and Option, or, printable ASCII only, as a dead key and
     Space. U.S. and ABC type as before. The exact time is checked before the first key.
   - A letter or digit with Command, held with it or by an earlier key down, goes to the key that gives it in the
     layout's Command layer; with Control alone, in its plain layer. The paste shortcut, the window's Edit > Paste
     and the clipboard's included, goes to the key that gives v under Command. A mapped key down is lifted by its key
     up.
   - An input method refuses text, while its layout maps shortcuts. A layout the Mac lacks, a character the layout
     lacks, no answer, or the login window of a machine set up with a layout other than U.S. or ABC refuses before the
     first key, saying which. A refusal names a layout by its system's identifier, typed as Windows' or macOS', and
     an account whose layout was not read counts as no answer.

   `auto` in `vm type` and `type_text` pastes what is refused. A refused `vm sign-in` says to sign in at the machine's
   window, and no attempt is spent. Keys without Command or Control, Option alone, and the window's own keys stay
   positions.
8. **Grey area.** Writing AppleLanguages and AppleLocale uses public API in a way Apple does not document.
   - Canary: the macOS base pins languages en-US and en-GB and region GB. Every base-mode run reads them back through
     `CFLocaleCopyPreferredLanguages` and `CFLocaleCopyCurrent`, in vm_info of an observe-only session, after a
     restart.
   - Fallback, if a release stops honouring the keys: the system language through `languagesetup` alone, and the region
     left to the person in System Settings > General > Language & Region. This ADR then records that limitation.
9. **The suite.** The base's set-up pins en-US and en-GB, GB, Europe/London and Dvorak, and fingerprints them. Every
   value differs from the Mac that runs the suite, and Dvorak moves every letter. The suite's checks of the locale,
   typing, shortcuts, paste and sign-in therefore prove this ADR on each run. `IntegrationTests.MacOSLocale` makes a
   French machine when `OSMATES_MACOS_LOCALE=1` is set beside `OSMATES_MACOS_IPSW`.
10. **Account name.** The account stays named after the Mac's user. Every creation run checks it: the account and the
    desktop. Nothing refuses the name. A set-up that never shows Finder already fails with the screen it read.

## Consequences

- A person's macOS machine types like their Mac from its first start, in their language, region and time zone, and
  agents type and use shortcuts on it as on a U.S. machine. An agent reads the zone and layout without admin rights.
- The set-up takes a few seconds more, within its 15 minutes.
- Text, shortcuts and pastes on macOS wait for one `locale/get` first, a short child process in the guest, and the
  library's refresh runs one while a macOS machine is selected.
- Agents and `vm sign-in` cannot type at the login window of a machine set up with a layout other than U.S. or ABC;
  the person signs in there. Machines sign in by themselves at start, so this follows only a logout.
- Text in an input method, or characters the guest's layout lacks, are pasted by `auto`. Text other than printable
  ASCII is still pasted, as `osmatesd` checks macOS text against U.S. first.
- A clone keeps its guest's settings, and a moved Mac does not move a machine's zone, as a PC that does not set its
  zone by itself.
- A macOS release that ignores the keys shows in every base run, and the fallback of point 8 applies. A Mac whose copy
  of a layout differs from the guest's types wrong keys; every base run types 1000 characters through Dvorak.
- A login window language that languagesetup does not take in its regional form stays English until the person
  changes it; the machine's info names it.
- The account name is checked by every creation the suite makes. A macOS that breaks it fails the creation at its first
  start, with the screen.

## Alternatives

- Refusing all text on layouts other than U.S. and ABC: the Mac already holds every Apple layout, and a refusal
  leaves agents without text on the very machines this ADR sets up.
- A key map read in the guest: the Mac's copy of an Apple layout gives the same keys without new guest code.
- `defaults write` as the account through the agent's program start: that process is outside the account's launchd
  domain, so its cfprefsd can write its own cached domain back over it.
- `com.apple.HIToolbox` preferences for the keyboard, here or at the login window: undocumented.
- Writing the guest's preference files from outside before its first boot: it changes the guest's data volume from
  outside, as ADR-0080 already declined.
- A configuration profile or MDM: they need a person or a registration.
- Driving System Settings with keys and Vision: it depends on localized screens.
- Refusing a user name equal to the Mac's: six creations show it works on 27.2.
- Selecting the layout before the set-up's keys: cmd+q and cmd+w would move with it.
- A second set of locale fields for macOS beside Windows': one request field serves both, and later Linux.

## Measurements

Point 10 on this Mac (macOS 27.0.1, 26A434):

- On 2026-11-01, `make macos-base` installed macOS 27.2 (26B123) with the account named after the Mac's user. It
  reached the desktop, the agent answered, and `makesABase` passed.
- On 2026-11-02, main `64cf02b`, a creation from the newest restore image passed `checksTheCreation`, which checks the
  account and the desktop.

## Amendments

- [ADR-0080](0080-macos-creation-installs-guest-agent.md) points 9 and 10: the guest
  steps run after Terminal is quit and Finder's Utilities window is closed, and before the settle. Locale
  setup is the step.

- [ADR-0112](0112-macos-tests-use-base-install-clones.md) point 3: the set-up's inputs gain the
  locale, which the base pins, and four files join the install code.

- [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) point 13: text on a macOS machine is typed on the guest's
  layout. Point 4: on macOS, letter and digit shortcuts from agents and the command line follow the guest's
  letters.

- [ADR-0104](0104-shared-errors-and-recovery-actions.md): `notTypeable` gains macOS's
  refusals, and the request's locale problems are explanations.

- [ADR-0115](0115-windows-installation-media-and-regional-settings.md)
  points 5, 7, 8 and 10: the Mac's layouts are Apple's alone, at most 8; a request's language, region,
  keyboards and time zone move from `WindowsChoices` to `LocaleChoices`, which Windows and macOS share, and
  Windows takes one language of it; macOS machines type on their own layout too.

- [ADR-0102](0102-guest-content-is-marked-and-bounded.md): the `tools/list` sizes and
  digests in its evidence are those after this ADR, and `GuestFields` marks the guest's locale strings.

- It records a grey area of [ADR-0002](0002-public-apis-only.md): AppleLanguages and AppleLocale are written
  through CFPreferences. [ADR-0017](0017-macos-machines.md) point 5 holds: the account is named after the
  Mac's user.

- Point 1 is amended by [ADR-0165](0165-linux-creation-sets-locale-time-zone-and-keyboard.md) on 2026-11-10: Linux
  machines that cloud-init sets up take `--language`, `--region`, `--keyboard` and `--time-zone`, and MCP's fields,
  as one language's glibc locale, a zone and up to four xkeyboard-config layouts. Point 4: `locale/get` also answers
  on Linux, from systemd-localed and systemd-timedated.

Tests: `IntegrationTests.MacOS`, `MacOSLocaleTests`, `MacKeyMapTests`, `MachineRequestProblemTests`, `MachineLibraryTests`, `MachineLibraryTests.resolvesTheLocaleOnceAtTheStart`, `MachineLibraryTests.keepsTheRequestAsGiven`, `MachineLibraryTests.aResumeKeepsTheLocaleTheMacHadAtTheStart`, `MachineLibraryTests.dropsDefaultsWhenTheCopyIsOlderThan27`, `MachineLibraryTests.theSetUpBootCarriesTheLocale`, `MachineLibraryTests.theMachineRecordsWhatItsSetUpSet`, `MachineLibraryTests.anAgentsCreationGetsUS`, `MacOSSetUpTests`, `MacOSSetUpTests.runsGuestStepsAfterTerminalAndFinderBeforeTheSettle`, `MacOSSetUpTests.runsGuestStepsWithTheAgentAtTheStop`, `MacOSSetUpTests.aFailedLocaleStepFailsNamingIt`, `MacOSSetUpTests.aResumeOnAnotherLayoutMapsItsKeys`, `MacOSSetUpTests.aResumeWithoutAMapPressesNothingAndEndsTerminal`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerTests.theSetUpSetsTheLocaleItWasGiven`, `VirtualMachineRunnerTests.whatTheGuestLackedIsRecorded`, `VirtualMachineRunnerTests.aResumeOnDvorakPressesItsKeys`, `VirtualMachineRunnerTests.aResumeOnALayoutThisMacLacksPressesNothing`, `VirtualMachineRunnerTests.aResumeOnABCPressesThePositions`, `VirtualMachineRunnerTests.typesOnUSAndABCAsToday`, `VirtualMachineRunnerTests.showsTheGuestsLocaleInItsStatus`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorTests.aSignInOnAnotherLayoutSaysToUseTheWindow`, `VirtualMachineSupervisorTests.aRefusedSignInIsNotAFailedLogon`, `VirtualMachineSupervisorTests.aTypingRequestWaitsForTheLayout`, `VirtualMachineSupervisorTests.theMachineKeepsWhatItsGuestDidNotSet`, `VirtualMachineSupervisorTests.takesWhatTheGuestDidNotSetOnlyFromAMacOSSetUp`, `FileMachineStoreTests.updatesAStagedMachineInPlace`, `MachineConfigurationTests.aMacOSMachineNamesTheLayoutsItsSetUpChose`, `GuestDataMarkingTests.typingRefusalsMarkTheGuestsLayout`, `InputSynthesizerTests`, `InputSynthesizerTests.keystrokesSendWhatTheirTypeRunsSend`, `InputSynthesizerTests.aKeystrokesRunLeavesModifiersItDidNotPress`, `InputSynthesizerTests.aCancelledKeystrokesRunLeavesItsModifierForTheCanceller`, `GuestAgentClientTests`, `GuestAgentClientTests.readsTheLocale`, `GuestAgentClientTests.keepsStrangeButBoundedValues`, `GuestAgentClientTests.closesOnlyOnWrongTypesAndOversizeValues`, `GuestAgentClientTests.setsTheLocaleAndReportsWhatWasMissing`, `GuestAgentClientTests.anAgentWithoutTheMethodsCountsAsNoAnswer`, `SystemHostLocaleTests`, `VirtualMachineToolboxLocaleTests`, `VirtualMachineToolboxCreationTests.vmCreateTakesTheLocale`, `MachineCreatorModelTests`, `MachineCreatorModelTests.macOSStartsAtThisMacsLanguageAndRegion`, `MachineCreatorModelTests.sendsNothingForThisMacsChoices`, `CreatorUITests.testMacOSStartsAtThisMacsLanguageAndRegion`, `MacOSBaseManifestTests.fingerprintsTheLocale`, `MCPStaticSurfaceTests.toolsListFitsItsBudget`, `locale::tests::reads_the_zone_again_while_it_reads_gmt`.

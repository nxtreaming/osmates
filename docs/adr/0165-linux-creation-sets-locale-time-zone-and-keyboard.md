---
status: proposed
date: 2026-11-10
---

# ADR-0165: A new Linux machine takes its locale, time zone and keyboard from cloud-init, and OSMates types only on US there

## Context

- Linux machines from the library's images and from disk images start with the image's locale, zone and keyboard:
  C.UTF-8, UTC and US. Windows and macOS machines take the Mac's (ADR-0115, ADR-0125), and `vm create` refused
  `--language`, `--region`, `--keyboard` and `--time-zone` for Linux.
- `HostLocale` and `HostLocaleSource` already read the Mac once per creation. ADR-0115 maps the Mac's enabled Apple
  layouts to Windows keyboards: a table of Apple layouts, then a layout's language to Microsoft's default input profile.
- cloud-init documents three modules for these, each run once per instance:
  - `locale` sets `LANG`. On Debian and Ubuntu it enables the locale's line in `/etc/locale.gen` from
    `/usr/share/i18n/SUPPORTED` and runs `locale-gen`; on Fedora it writes `/etc/locale.conf`.
  - `timezone` links `/etc/localtime` to the zone's file and fails for a zone the guest lacks.
  - `keyboard` takes `layout`, `model` (pc105), `variant` and `options`. Debian and Ubuntu write
    `/etc/default/keyboard` and restart console-setup; Fedora runs `localectl set-x11-keymap`. Upstream's
    `cloud.cfg` lists it for every variant but the RHEL family, Fedora included.
- glibc's `localedata/SUPPORTED` names the locales a guest can generate. Release 2.42 has 312 with UTF-8 and no
  modifier; it has `en_GB` and `en_IN`, and no `en_VN` or `en_DE`.
- Fedora splits glibc's locales into `glibc-langpack-<language>` packages. Fedora 44 Cloud Base's kiwi description
  installs `glibc-langpack-en` alone, and cloud-init's `locale` module installs none on Fedora, so a `LANG` of another
  language names a locale the guest lacks and programs fall back to C.
- xkeyboard-config's `rules/base.xml` names X11 layouts and variants, such as `fr` and `us(dvorak)`. X11 keeps at most
  four groups. In its symbols, v sits on the US `.` key in `us(dvorak)`, on `,` in `us(dvorak-r)` and on `c` in
  `tr(f)`.
- cloud-init merges cloud-config parts in order, a part without `merge_how` by `dict(replace)+list()+str()`
  (ADR-0090). OSMates' part comes after the person's with `no_replace`, which recurses into maps: a person's
  `keyboard: {layout: fr}` would keep OSMates' variant.
- systemd-localed (`org.freedesktop.locale1`) gives `Locale`, `X11Layout`, `X11Variant` and `VConsoleKeymap`, and
  systemd-timedated (`org.freedesktop.timedate1`) `Timezone`, on the system bus; `localectl` and `timedatectl` show
  them. Debian's localed reads `/etc/default/keyboard`. A desktop's own per-user layout setting is not among them.
- OSMates types Linux text as US key positions, after osmatesd checks it is printable ASCII (ADR-0115 point 8), and
  pastes with Control and the V key (ADR-0045). On another layout those keys give other characters.

## Decision

1. **Where.** A Linux machine whose seed OSMates writes and whose template takes user-data takes `--language`,
   `--region`, `--keyboard` and `--time-zone`, and MCP's `language`, `region`, `keyboard` and `time_zone`: the
   library's images, their desktops and disk images. Omarchy's installer, the template for agents and imported
   machines refuse them, as they refuse user-data.
2. **Values.** `osmatesd` resolves them once when the creation begins, from the request and the Mac, keeps them in the
   creation, then in the machine's `source.linuxLocale`:
   - the locale is one language's UTF-8 locale of glibc's, `de_DE.UTF-8`. Given a region, the language goes with it;
     else with the Mac's region, the region its tag names, then the language's likely one. A region writes the
     language in the tag's script, or its likely one, so `zh-Hant` takes `zh_TW`. A given language or region glibc has
     no locale for is refused with the regions it has; the Mac's language without one leaves the image's locale. An
     image that cannot generate other locales lists the languages it holds, `en` for `fedora-44`: another given
     language, or a given region with the Mac's, is refused naming them, and the Mac's other language leaves the
     image's locale;
   - the zone is an IANA zone the Mac knows;
   - the keyboards are xkeyboard-config layouts, at most four. The Mac's enabled Apple layouts go through ADR-0115's
     mapping to a Windows keyboard, and that keyboard through one table to its xkeyboard-config layout, so one
     mapping serves both systems. A given entry is a layout of that table or an Apple layout ID. US goes first when
     the first cannot type ASCII, as on Windows. More than one gets `grp:alt_shift_toggle`, Debian's
     keyboard-configuration default. An agent's machine gets `us`.
3. **The seed.** The values go to cloud-init's `locale`, `timezone` and `keyboard` keys. Without user-data they join
   OSMates' cloud-config. With user-data they are a cloud-config part before the person's, so the person's part
   replaces each key it sets, the keyboard map whole: the person's user-data wins. OSMates' account and agent stay
   last. A clone's seed has none, since a clone is a new instance and would set them again over its guest's.
4. **Reading.** On Linux the agent answers `locale/get` from localed and timedated over the system bus within 2
   seconds: `timeZone`, `locale` from `LANG`, and `layout` as `us,fr(azerty)`, else the console keymap. Values past
   the host's bounds are left out. `vm info`, `vm_info` and the machine's detail show them, marked as the guest's,
   else what cloud-init was given.
5. **Typing.** Before text or a paste, the worker asks `locale/get`. OSMates types only when the guest's layout is
   `us` alone; any other refuses before the first key, naming it, and `auto` in `vm type` and `type_text` pastes.
   Without an answer, a machine whose cloud-init was given another layout refuses once that cloud-init is known to
   have run: always for a library image, and for a disk image once its agent has answered, in this run or before,
   since the image may lack cloud-init. A machine set up with `us`, or not at all, and a disk image whose agent never
   answered type on US, as before, so the agent's install command can be typed. Pastes press Control with the key
   that gives v on the first layout. Other keys stay US positions.

## Consequences

- A person's Linux machine starts in their language, zone and keyboard, also on the console and in a desktop's first
  session, and agents' machines keep US.
- The Mac's `en_VN`, which glibc lacks, gives `en_US.UTF-8`; the creator says why.
- A Fedora machine takes English locales alone; on a Mac in another language it keeps Fedora's `LANG`, and the
  person installs the language pack in the guest for another.
- Text on a Linux machine with another layout is pasted, which needs the agent's clipboard (ADR-0045), so a console
  without a desktop takes no text from `vm type` until its layout is US. Typing never gives other characters than
  asked, as far as localed tells the layout.
- A desktop's own layout setting, changed after creation, is not read: on a machine set up with `us`, OSMates types
  US positions there.
- Typing and pastes on Linux wait for one `locale/get` first, up to 2 seconds.
- An image whose cloud-init lacks a module keeps its own value, and `vm info` shows it; cloud-init logs why. A disk
  image without the locale's data, which cloud-init installs only where the distribution's `locales` package can
  generate it, names it in `LANG` while programs fall back to C.
- A disk image whose agent never answered is typed on as US. If its cloud-init set another layout before the agent's
  first answer, text typed in that window gives that layout's characters. Only its first run has that window.
- Layouts outside the table, which a person sets in user-data or later, refuse text; their paste key is V's position.

## Alternatives

- A second table from Apple layouts to xkeyboard-config: two mappings would drift; the Windows keyboard is already
  chosen for each Mac layout.
- Typing through a key map of the guest's layout: the host has no xkeyboard-config, the agent would need
  libxkbcommon, and X11's active group is not visible from a system service.
- Writing `/etc/default/keyboard`, `/etc/locale.conf` or `/etc/localtime` from a per-instance script: cloud-init's
  modules do it for each distribution, and the person's user-data can override them.
- Putting the values in OSMates' last part: `no_replace` merges a person's keyboard map with OSMates' variant.
- Installing glibc language packs or `locales` from the network, such as Fedora's `glibc-langpack-de`: the first
  boot would depend on a mirror, and cloud-init's package step runs before the agent's install.
- Refusing text on a disk image whose agent never answered: an image without cloud-init could not be typed into, and
  the agent's install command is typed at its console.

## Amendments

- Amended by [ADR-0173](0173-linux-installers-from-an-answer-disc.md) on 2026-11-10: point 1 also takes an
  installer whose own sections set them, Ubuntu Server's and Fedora Server's from their ISOs, which take no
  user-data. Their values go to autoinstall's `locale`, `keyboard` and `timezone`, and to the kickstart's `lang`,
  `keyboard` and `timezone`, not to cloud-init's modules. Fedora's DVD holds every language, so point 2's limit to
  Fedora Cloud's English does not apply to it.
- Point 3 is amended on 2026-11-13: Debian 13 machines kept `LANG=C.UTF-8`. Their image has the `locales` package,
  but its cloud-init, 25.1.4, runs `locale-gen <locale>`, and Debian's `locale-gen` takes no locale and builds only
  the lines `/etc/locale.gen` enables, so `update-locale` then refuses the locale as invalid (cloud-init issue 6471,
  fixed after 25.1.4). The context's account of the module is upstream's later code. OSMates' cloud-config part
  appends `<locale> UTF-8` to `/etc/locale.gen` through `write_files`, which runs before the `locale` module, for an
  image without a fixed list of locales, the catalog's Fedora Cloud being the one with one. It sits in OSMates' last
  part, whose lists join the person's `write_files`; a person's own `locale` key gets no such line. An image without
  `locales` is installed one by cloud-init, whose package set-up comments the line out again: such an image keeps
  `LANG` as the consequences say.

Tests: `CloudInitSeedTests.listsTheLocaleForLocaleGen`, `LinuxLocaleTests`, `LinuxKeyboardsTests`, `CloudInitSeedTests.setsTheLocaleZoneAndKeyboard`, `CloudInitSeedTests.thePersonsUserDataWinsOverTheLocale`, `MachineRequestProblemTests.linuxTakesALocaleWhereCloudInitSetsItUp`, `MachineLibraryTests.aLinuxCreationRecordsTheLocaleAndItsSeedCarriesIt`, `MachineLibraryTests.aLinuxCreationStartsAtTheMacs`, `MachineLibraryTests.refusesALinuxLocaleGlibcLacks`, `MachineLibraryTests.anOmarchyMachineHasNoLocale`, `VirtualMachineRunnerTests.aLinuxGuestWithoutAnAnswerTypesOnUS`, `VirtualMachineRunnerTests.aLinuxGuestOnAnotherLayoutRefusesTextAndMovesThePasteKey`, `VirtualMachineRunnerTests.aLinuxGuestSetUpWithAnotherLayoutRefusesWithoutAnAnswer`, `VirtualMachineToolboxLocaleTests.describesALinuxGuestsLocale`, `MachineCreatorModelTests.linuxStartsAtThisMacsLocale`, `MachineCreatorModelTests.linuxSendsWhatIsChosenAndChecksItOnThisMac`, `MachineCreatorModelTests.fedoraOffersItsEnglishLocalesOnly`, `LinuxLocaleTests.staysWithinTheLocalesOfAnImageThatCannotGenerateOthers`, `MachineTemplateTests.onlyFedoraLimitsItsLocales`, `MachineLibraryTests.aFedoraMachineKeepsItsLocaleForAnotherLanguage`, `MachineConfigurationTests.aLinuxMachineNamesTheLayoutsItsCloudInitWasGiven`, `VirtualMachineRunnerTests.aDiskImageWhoseAgentNeverAnsweredTypesOnUS`, `IntegrationTests.LinuxLocale`, `locale::linux::tests`.

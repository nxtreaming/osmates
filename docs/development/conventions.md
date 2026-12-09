# Code conventions

Use these rules to place code, keep the interface consistent and change the API safely.

## Where code goes

| Change | Place |
|---|---|
| A new module | `Packages/OSMatesCore` when `osmatesd`, `osmates` or `osmates-remoted` and another program link it and no ADR keeps it to fewer programs, `Packages/OSMatesKit` otherwise; its tests in `Packages/OSMatesKit/Tests` either way, and the shared modules an OSMatesKit module or a program imports in `SharedModuleImportsTests` ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)) |
| A value, identifier or validation rule | `OSMatesDomain` |
| A key of `config.json` | `OSMatesDomain`; from the first release on, an optional key whose absence means what the machine did before it, or a new `MachineConfiguration` version with its migration and a line under Changed in the release's text ([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)) |
| A key or origin of a snapshot's `manifest.json` | `OSMatesDomain`; from the first release on, only optional keys and new `SnapshotOrigin` cases, whose snapshots an earlier build leaves out of its listing and keeps on disk ([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)) |
| An ID a guest sees, such as a USB or PCI ID | `OSMatesHypervisor/DeviceIdentifiers.swift` and the table of [ADR-0057](../adr/0057-device-ids.md); the serial port's product string is also part of the bootstrap |
| Behavior that coordinates machines, workers or networks | a use case in `OSMatesApplication/UseCases` |
| Something a use case needs from the outside world | a port in `OSMatesApplication/Ports`, implemented by an adapter and faked in `OSMatesTesting` |
| A message between processes | `OSMatesContracts`; the bootstrap of [ADR-0093](../adr/0093-daemon-updates-restore-running-machines.md) in `UpdateBootstrap.swift`, `BootstrapMessages.swift` and `Packages/OSMatesKit/Tests/OSMatesXPCTests/Fixtures/update-bootstrap.json` stays as it is from the first release on |
| Code that calls an Apple framework | the adapter module for that framework |
| A program of the Mac that host code waits for | `ChildProcess.run` in `OSMatesProcess`, which holds no Swift concurrency thread while the program runs and ends it at its limit or a cancel, or `ChildProcess.succeeding` for a tool run for what it prints; no wait on a pipe, a group or `waitUntilExit` in async code. A failure is a `ToolFailure`, and a catch maps to its own error only what its rule recognizes; anything else leaves with the command, how it ended and what the tool said, and the place joins the table of [ADR-0244](../adr/0244-system-tool-failures-keep-their-words.md) with a test |
| Code on a Core Audio realtime thread | `OSMatesAudioRealtime`, in C and Objective-C, which the SDK's realtime-safe initializers need, and nothing that blocks: the target treats function-effect warnings as errors ([ADR-0099](../adr/0099-engine-uses-usb-audio.md)) |
| Code that runs in a guest | `osmates-agent/` (Rust); its protocol changes with `OSMatesGuestAgent` and ADR-0032, except the bootstrap of ADR-0040 and `osmates-agent/tests/fixtures/bootstrap.json`, which stay as they are from the first release on |
| An MCP tool | `OSMatesMCP`, the corresponding CLI command and the plugin skill; see [MCP tools](#mcp-tools). |
| Code or data from another project that the app links, carries or downloads | a folder in `ThirdParty` with its license and notices unchanged, a README and `component.json` ([`ThirdParty/README.md`](../../ThirdParty/README.md)); code linked into anything OSMates ships must pass the license policy, which every build checks ([ADR-0087](../adr/0087-open-source-notices-and-sbom.md)) |
| An error a person or an agent can act on | its words in `ServiceError.explanation` or the Domain cause, its steps as `RecoveryAction`, and how each surface runs them in `CommandLineRecovery`, `MCPRecovery` and the app's `RecoveryText`; no OSMates command, flag or tool in the words, which `ServiceWordsScanTests` checks ([ADR-0104](../adr/0104-shared-errors-and-recovery-actions.md)) |
| What a Mac's edition allows | a gate that reads `Entitlement.features` from `EditionSource`, which osmatesd decides, and an `EditionFeature` case for a Pro or Team feature; the feature's code stays here under the MIT License, and the official app's private package holds only the account ([ADR-0164](../adr/0164-free-pro-and-team-editions.md), [ADR-0238](../adr/0238-free-for-every-use.md)) |
| Speaking ACP with the person's own coding agent | `OSMatesACP`, over the `LocalAgents` port; the agent's process in Platform's `ChildLocalAgents`, its fake in `FakeACPAgent` ([ADR-0200](../adr/0200-the-persons-own-agent-over-acp.md)) |
| Drafting a machine with Apple's on-device model | `OSMatesLanguageModel`, over the `MachineDrafter` port; the tools' answers in `MachineDraftFacts`, the check in Domain's `MachineDraft.fitted`, its fake in `FakeMachineDrafter` ([ADR-0201](../adr/0201-setup-assistant-on-apples-on-device-model.md)) |
| A library that lets programs in another language drive machines | `sdk/<language>`, on `osmates agent call` and the published schemas, with a fake transport for its tests ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| A plugin that connects another tool to OSMates | `integrations/<tool>`: on an SDK when the tool acts for an agent, or on the person's commands with `--json` when it acts for the person ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)) |
| Wiring, argument parsing, process lifetime | the executable target |
| A UI model: its state, its rules and the requests it makes | `OSMatesPresentation`, an `@MainActor @Observable` model that returns typed values, tested with fakes in `Packages/OSMatesKit/Tests` |
| A view of the app or the worker, SwiftUI or AppKit, and its words | `OSMatesInterface`, with its text in `Resources/Localizable.xcstrings` and its behavior tests in `Packages/OSMatesKit/Tests/OSMatesInterfaceTests` ([ADR-0047](../adr/0047-library-window-and-machine-creator.md) point 2) |
| The App, its scenes, the delegates, window controllers and menus that compose views | the `OSMates` and `OSMatesWorker` targets, their text in `OSMates/Localizable.xcstrings` and `OSMatesWorker/Localizable.xcstrings` |
| Sending the library to a machine, one of its views or an Agents destination from any window | `LibraryNavigation` from the environment, then the library window; the destination takes what was asked once it shows ([Library navigation](#library-navigation), [ADR-0155](../adr/0155-library-window-and-shared-engine.md)) |
| Opening Settings at a pane or a setting from any window | `SettingsNavigation` from the environment and its `show(_:with:)` with the environment's `openWindow`, which opens the Settings window ([Settings navigation](#settings-navigation), [ADR-0218](../adr/0218-settings-window-toolbar-and-history.md)) |
| A setting in Settings | its row or section marked with `.settingsItem(_:)` and an entry in `SettingsItem` with its title and keywords; `SettingsIndexTests` fails until both are there ([Settings navigation](#settings-navigation)) |
| A setting in Machine Settings | its row or section marked with `.settingsItem(_:)`, an entry in `MachineSettingsItem` with its title, keywords and the case of `isShown(by:screen:)` that says which machines show it, and a state in `MachineSettingsFixtures` that shows it; `MachineSettingsIndexTests` fails until they agree ([Settings navigation](#settings-navigation)) |
| A word or symbol both the app and the worker show: a machine's status, an action's title, a confirmation, a failure's button | `OSMatesInterface`, read from the engine's types (`MachineStatus`, `MachineAction`), never a copy per surface |
| An AppKit control that imports no model, such as `ListingTable` | `OSMatesInterface`, in `Tables/`, where package tests run it; the views hand it their rows and text ([ADR-0047](../adr/0047-library-window-and-machine-creator.md) point 2) |
| Crash reports and usage statistics | the summaries and `ReportEnvelope` in `OSMatesDomain`, whose checks match the site's, with `Fixtures/Reports` as the contract both repositories test against; the `Reporter` use case; `OSMatesReports` (outbox, transport, MetricKit, switches), which only the app links; and `ReportsModel` in `OSMatesPresentation` ([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)) |

Follow the dependency rules in [Architecture](../architecture.md#layers).
The [module map](../architecture.md#module-map) lists the layers and their modules.

### MCP tools

An MCP tool needs these definitions and checks:

- Define it in `OSMatesMCP/ToolDefinitions.swift`. `ToolSchemaTests` checks it, and `MCPStaticSurfaceTests` enforces
  the `tools/list` budget: 8,000 bytes per tool and 64,000 per listing, with descriptions limited to 1,024 UTF-16
  code units and instructions to 4,096. It prints each profile's total as a notice in CI
  ([ADR-0120](../adr/0120-mcp-tool-list-size-budget.md)).
- List its operation in `ToolOperations.swift`, which profiles use to select tools. A tool has one operation,
  except `vm_run`, which has two. Classify its requests with an `AgentOperation` in osmatesd
  ([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md)).
- For a computer-use tool, add an `osmates agent` command in `OSMatesCLI/AgentScreenCommands.swift` and build its
  arguments in `OSMatesMCP/AgentCommandLine.swift`. Add a row to `AgentCommandLineTests`;
  `AgentCommandReferenceTests` checks it against the reference.
- Update the skill in `plugins/osmates` if tool usage changes, and its copy in `OSMatesMCP/ToolboxSkills.swift`, which
  `osmates mcp` serves. `SkillTests` holds the two equal and the skill within 4,096 bytes, its front matter one
  `key: <JSON value>` a line ([ADR-0143](../adr/0143-agent-commands-share-mcp-sessions.md),
  [ADR-0241](../adr/0241-mcp-serves-the-agent-skill.md)).
- For `screen_elements`, keep each read mode within the limits `ElementReadBudgetTests` checks against the recorded
  trees in `OSMatesMCPTests/Fixtures/Elements`
  ([ADR-0142](../adr/0142-bounded-accessibility-reads-and-incremental-updates.md)).

## Interface conventions

The app and the worker use the design language of the newest macOS they run on, through Apple's public APIs: Liquid
Glass on macOS 26 and 27. Native means current. Default controls stacked in a grey form are unfinished, and a screen
that would look at home on macOS 12 fails review. Building from system parts is about how a view is made, not how much
design it gets: compose system controls with care, never re-create one. `make lint` holds what a search can find (see
[Checks](#checks)), and review holds the rest against Apple's own apps on the same macOS
([ADR-0231](../adr/0231-current-macos-design-language.md)).

### Glass and layers

- Liquid Glass is the controls and navigation layer: toolbars, sidebars, floating bars and the buttons in them. Content
  (text, lists, choices, progress, forms) sits on the window's own background.
- Glass comes from the system: the bars and sheets that carry it, `.buttonStyle(.glass)` and `.glassProminent`, and
  `glassEffect` on a custom control inside a `GlassEffectContainer` with the controls beside it, so they blend and
  morph together.
- No glass on content, no glass or material cards, no glass on glass, and no imitation glass made of a blur and an
  overlay.
- A floating bar goes in a `safeAreaBar`, with no divider and no background of its own. The scroll edge effect, left
  automatic, separates it from content, and at rest no content sits under it.
- Status that isn't a control isn't glass: it is plain text and a system `ProgressView`.

### Layout

- One title per view, leading: `.largeTitle.bold()` or `.title`, then a short lead line in `.title3` with
  `.secondary`, then `.body`. Only the macOS text styles.
- A window or a sheet takes its content's size: `.windowResizability(.contentSize)` with `.windowResizeAnchor(.top)`,
  `.presentationSizing(.fitted)` with a minimum and an ideal size, and `.defaultSize` for a window people resize. Never
  `.frame(width:)` with a number on a sheet or a window, nor `.presentationSizing(.form)`, a fixed 470 x 400 on
  macOS 27.
- Where the content titles itself, `.toolbar(removing: .title)` hides the drawn title and keeps it for the Window menu
  and VoiceOver. A toolbar with no items hides its background.
- Content gets room: the system's spacing and margins (`scenePadding`). A dense stack of rows is a settings pane, not a
  first-run screen or a dialog.
- The app icon shows once, where the app introduces itself. Elsewhere a hierarchical SF Symbol heads a view.

### Controls

- Setup, onboarding and empty states use `.controlSize(.extraLarge)`, 36 points on macOS 27. Everyday windows use the
  size Apple's apps use for the same job.
- One prominent action per view, on the trailing side: `.buttonStyle(.glassProminent)`, the default action when it is
  safe ([Keyboard and accessibility](#keyboard-and-accessibility)). The others are `.glass` at the same size. Style
  marks the primary, not size, and capsule shapes stay automatic.
- A choice between a few options is a stack of large toggle buttons, not radio rows: `Toggle` with
  `.toggleStyle(.button)`, a `Label` with a symbol, a title and a detail line, `.buttonSizing(.flexible)` and
  `.buttonBorderShape(.roundedRectangle)`. The detail stays in the label's color, since `.secondary` on the selected
  fill is blue on blue.
- The control fits the choice: a segmented picker for a mode, a menu for many options, a switch for on and off, a list
  with selection for items.
- Push buttons in a row go in `ButtonRow` (`OSMatesInterface/Layout`), which stacks them when their titles do not fit.

### Appearance

| Do | Don't |
|---|---|
| Corners from their container: `ConcentricRectangle`, `.rect(corners: .concentric(minimum:))`, `.containerShape(_:)` | A fixed corner radius, a drawn border or capsule |
| Secondary text with `.foregroundStyle(.secondary)`; a grouped form's values with `.foregroundStyle(.primary)`, as `ReadableRow` draws them | Red text for errors, `.foregroundStyle(.red)`, `Color.red`, `NSColor.systemRed` |
| An error or a warning as a `Label` with `xmark.octagon.fill` or `exclamationmark.triangle.fill` in `.multicolor`, the text in the normal color, or `ExplanationView` | Color as the only signal |
| Two facts as title and subtitle, three as title, subtitle and a trailing value, or `LabeledContent` rows | Facts joined with a middle dot or a dash |
| State as a word with its SF Symbol from `OSMatesInterface` (`MachineStatusLabel`) | Capsule badges, colored dots, a filled circle for running |
| Exact text (commands, keys, JSON) as selectable `.monospaced()` text in a form row, or a `GroupBox` for a block | Code on a rounded fill |
| Empty, failed and unavailable states as `ContentUnavailableView`, each with its next action | A blank table, or "None" after a failed read |
| Content images at fit size or the system icon size | Placeholders and spinners drawn in shapes |
| System fonts through the text styles, section headers from `Section` | `.font(.system(size:))`, bold or all-caps headers made by hand |
| SF Symbols 7, hierarchical or monochrome; a symbol effect such as `.drawOn` for a state that changed | Tinted symbols, symbol effects as decoration |
| The accent on the primary action and the selection, as the system draws them, and on the one custom overlay, the agent's pointer | Purple, `.tint` for decoration, shadows, gradients, a forced dark appearance |
| Motion from the system: glass morphing with `glassEffectID`, symbol effects, system transitions; a crossfade or none under Reduce Motion (`accessibilityReduceMotion`, `.symbolEffectsRemoved()`) | Motion for its own sake |
| The system's drop highlight | A drawn drop border |

### On macOS 26

Every API above is in macOS 26 but a few of macOS 27's: AppKit's `cornerConfiguration` with `.containerConcentric`,
`textInputBorderShape`, `.textFieldStyle(.bordered)` and `.pickerStyle(.tabs)`. Each sits in one helper in
`OSMatesInterface`, gated as [The previous macOS](#rules-every-change-follows) says, with 26.4's closest system style
as its fallback and the same layout. macOS 26 gets the same screen, never a second design.

### Words

- Title Case for window titles, menu items, buttons, toolbar labels, section headers and tabs ("Take Snapshot…", "Show
  Agent Activity"); sentence case for descriptions, footers, help tags, alerts that ask and notifications ("Delete
  “Ubuntu”?", "Ubuntu is ready").
- An ellipsis only when the command asks for more before it acts.
- Machine and file names in curly double quotes in sentences and titles: “Build Server”.
- Words name a machine by its name; commands, file names and ssh by its host name; clients address it by its
  identifier ([ADR-0235](../adr/0235-machine-names-and-host-names.md)).
- One word per idea: Start a stopped machine, Resume a suspended or paused one, Shut Down asks the guest, Force Stop cuts
  power, Restart. Stopped and Failed are states. "Machine", never "VM" or "guest" in the app's own words, but where
  guest names the system inside.
- Name what happens, not the mechanism; no SHA-256, JSON-RPC or relay ratios in primary text.
- A button says its action; never OK for a choice. Cancel cancels.
- No em dash and no middle dot in any string.
- Every string the app or the worker shows is in a String Catalog: the app's, the worker's or `OSMatesInterface`'s.
  Text osmatesd words, explanations and notices, shows as osmatesd gives it.

### Keyboard and accessibility

- Every command is in a menu, with the standard shortcut where one exists.
- `.keyboardShortcut(.defaultAction)` only on a safe affirmative button (Continue, Create, Connect, Save Diagnostics,
  Finish Update, Revert when the state is saved first); never on Allow, Delete, Force Stop, Revoke, Disconnect or Undo
  Agent Session.
- Escape cancels every sheet; an approval's Escape is Don't Allow. A sheet whose last button is Done or Close takes
  Escape with `.onExitCommand`.
- An alert's lone OK has the cancel role and `.keyboardShortcut(.defaultAction)`, so Return and Escape both close it.
  An `NSAlert`'s Cancel gets `keyEquivalent = "\u{1b}"` in code.
- A sheet puts the focus on its list or its first field, also on a field that shows after a step. A long `Form` asks for
  it once from the `Form`, not from a row's `onAppear`, which runs again as the row scrolls back in.
- A row that combines its children gives a label and a value; an icon-only button has a label; decoration is hidden.
- A group of choice toggles is one labeled container (`.accessibilityElement(children: .contain)`), and each toggle
  reads as selected or not.
- A spinner says what it waits for, with its own label or combined with the text beside it.
- A button every row repeats names its row's item for VoiceOver: "Revoke “ci”…".
- Nothing is told by color alone.

### How a screen is made

1. **Specimen first.** For a new or redone screen, put 2 to 4 variants of the candidate system controls side by side
   in a preview or a small test window, capture them in light and dark, and pick by looking.
2. **Build the chosen variant** and check it in the real running window, where the window server draws the title
   bar, toolbar, glass and sheet presentation ([Interface checks](testing.md#interface-checks)).
3. **Check every appearance:** light, dark, the inactive window (`appearsActive`), Reduce Transparency, Increase
   Contrast (`colorSchemeContrast`) and, on macOS 27, Show Borders (`accessibilityShowBorders`). System controls adapt
   by themselves; a custom piece reads these values.
4. **Compare before review.** Put a screenshot beside the closest screen of an Apple app on the same macOS, such as
   System Settings, Xcode, Games, Passwords, Journal, Preview or Setup Assistant, and fix what looks older, denser or
   flatter.
5. **Attach it to the pull request:** the variants and why one won, the comparison, and before and after screenshots
   in light and dark ([pull request requirements](../../CONTRIBUTING.md#commits-and-pull-requests)).

Review asks whether the screen would look at home in Apple's own apps on macOS 26 or 27. If not, it isn't done.

### Checks

- `make build` runs `scripts/build/sync-strings.sh`, which brings each String Catalog in step with the strings the build
  extracted, as only an Xcode IDE build does by itself. Commit what it writes; a rebase takes main's catalog and builds
  again rather than merging one by hand.
- `make lint` runs `scripts/check/check-interface.sh` over `OSMates/`, `OSMatesWorker/` and `OSMatesInterface`. It
  rejects red text (including implicit `.red` and `.systemRed`), color literals, drawn rounded rectangles and
  capsules, a fixed corner radius in any form (`cornerRadius`, a `.fixed` or numeric corner, a button's
  `.roundedRectangle(radius:)`), shadows, gradients, blurs, fixed font sizes and widths, em dashes and middle dots in
  strings, and status words outside `OSMatesInterface`. It also rejects keys missing from a String Catalog. An
  interpolation whose type extraction cannot infer matches any format specifier.
  `scripts/test/test-check-interface.sh` checks these rules.
- The check takes the system's concentric shapes and the glass APIs. A search can't tell content from controls, so
  review holds where glass goes.
- A measured exception needs one line per occurrence in `scripts/check/check-interface/allowed.txt`. Today they are
  Find Machines' status words, which App Intents' metadata takes only as literals. An entry whose file or matching
  occurrence is gone also fails. The agent's pointer is the one custom drawing without a system replacement; it shapes
  its name's material with a mask image. Run `scripts/check/check-interface.sh --list` to list every matching
  occurrence.
- No test renders a view into images. A view's words, navigation and layout have behavior tests over fixtures, and the
  rest is checked on the real running window ([Interface checks](testing.md#interface-checks)).

## API changes

The command line's commands, options, `--json` output, error object and exit statuses, the MCP tools with their
arguments and structured content, and the error codes are one API, versioned by OSMates' own version under SemVer
([ADR-0130](../adr/0130-api-versioning-and-published-json-schemas.md)).
[API compatibility](https://osmates.com/docs/api) says what users may rely on.

- Update the [generated reference](docs.md#generated-reference). `make api-baseline` then
  `swift test --package-path Packages/OSMatesKit --filter APIBaselineTests` prints each change since the last release
  as an `::notice title=API::` line, as CI does on every pull request.
- From 1.0.0, a breaking change (a command, option, tool, status, code or field removed, made required or narrowed)
  waits for the next major, and an addition needs a minor release; CI fails otherwise. Within a major, a new output
  property is optional.
- A command that takes `--json` conforms to `JSONCommand` and holds `@OptionGroup var output: OutputOptions<T>`, `T`
  the Codable type it prints, with `form` `.lines` when it prints one value a line; a second type it prints with a
  flag is `JSONOutput<T, A>` with `alternativeFlag`. A command that exits with statuses beyond the common ones
  conforms to `CommandExitStatuses`. `make docs-reference` fails on a `--json` command that doesn't conform, on a
  `--help`, `-h`, `help` or `--version` of the built `osmates` that does not exit 0 with its text on standard output
  alone, and on a wrong command line that does not exit 64.
- A new MCP tool gets a case in `ToolOutputs`, the schema of its structured content from the types it encodes, also
  when its result holds an image; `ToolOutputsTests` fails until it has one, and every MCP test validates the tool's
  results against it. The server leaves structured content out of a result with an image, but for a failure's
  `error`, so its text says everything too.
- An `osmates agent` command conforms to `AgentToolCommand`, which names its tool: its `--json` prints that tool's
  structured content and its failures MCP's error object, `osmates api-reference` gives it the tool's output, and
  statuses beyond the common ones come from `CommandExitStatuses`, as for the other commands
  ([ADR-0143](../adr/0143-agent-commands-share-mcp-sessions.md)).
- The schemas come from the Codable types (`TypeSchema`): a new raw enum under an output is `CaseIterable`, an enum
  with associated values conforms to `EncodedCases` in its own file, and a type with hand-written Codable conforms to
  `SchemaDescribed` (`OSMatesAPI`): a Domain type in `DomainSchemas.swift`, an adapter's type in its own module.
  `make docs-reference` stops naming the type and the path until it does.
- A new `ServiceError` case is listed in `ServiceError.EncodedCase` and has a sample in `ServiceErrorSamples`; the
  build fails until it is.
- A command fails by throwing: a `ServiceError`, a `CommandLineFailure` for a failed check (`checkFailed`) or a
  Control-C (`interrupted`), or a `ValidationError` for input found wrong while it runs. A check that reads only the
  command line goes in `validate()` or an argument's `transform`, so it exits 64 before the command runs. Never print
  an error and exit by hand. An MCP tool fails with `MCPToolResult.failure(_:)` or `MCPRecovery`, so every `isError`
  result carries `error`, and no structured content holds `null`.
- A duration in an output is `Milliseconds`, never `Duration`, named for what it measures without a unit (`elapsed`).
  A tool's argument names its unit (`wait_seconds`).
- Output keys are camelCase: a property's Swift name, and in a result built by hand the same style (`frameId`). Tool
  arguments keep snake_case. `PublishedShapesTests` scans the reference for both, and for the next two rules
  ([ADR-0169](../adr/0169-api-shapes-before-version-one.md)).
- Every value of an enum's case has a label: Swift's, or one in the case's `CodingKeys` (SE-0295). An enum under an
  output that mixes cases with and without values codes itself with `CaseDecoder` and `CaseEncoder`, so a case
  without values is its name.
- An output holds `MachineDetails` for a machine, never `MachineConfiguration`; an `Explanation` and `HostText` encode
  as their surface's form, which `CommandLineJSON` and MCP's encoder set.

## Rules every change follows

- **Public APIs only.** No private SPI, no undocumented behavior, no workarounds for SIP, TCC or guest OS
  requirements ([ADR-0002](../adr/0002-public-apis-only.md)).
- **The previous macOS.** The deployment target is macOS 26.4 ([ADR-0221](../adr/0221-current-and-previous-macos.md)).
  - An API later than 26.4 needs a case of `MacOSFeature` in `OSMatesDomain`, and its gate reads
    `host.has(feature)` together with `#available`, with `host` the `HostMacOS` osmatesd gives: `HostCapacity.macOS`
    in clients, `MachineAssignment.macOS` in a worker, the `macOS` an engine's `makeMachine` takes.
  - A macOS 27 type never sits in a stored property: its code goes in an `@available` adapter behind a protocol without
    availability.
  - A person who lacks a feature reads `HostMacOS.unavailable(_:)` under its setting, which stays while it is on so
    that it can go off.
  - Test both branches with an injected `HostMacOS`; a test that calls a macOS 27 API is `@available(macOS 27.0, *)`.
  - A test of how a macOS tool or file system behaves, such as `diskutil` or `hdiutil`, goes in a suite that
    `scripts/test/previous-macos.sh` lists, which CI runs on macOS 26 too
    ([ADR-0247](../adr/0247-host-tests-on-macos-26-in-ci.md)).
  - C and Objective-C fail on an unguarded API, so guard it with `@available` there too.
- **Style.** Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/)
  and keep `make lint` clean (`make format` fixes most findings). Do not force-unwrap, force-try or use
  implicitly unwrapped optionals. Name protocols by role, without a `Protocol` suffix.
  Swift formatting uses the root `.swift-format`; the guest agent uses `cargo fmt` and is checked with `cargo clippy`.
  Editors use `.editorconfig`.
- **Dependency pins.** A script that fetches a third-party component reads its pin from that component's
  `ThirdParty/<id>/component.json`.
- **Changes to another project's code.** A commit on the component's fork in the `osmates` organization, sent
  upstream as its own merge request, never a patch file ([ADR-0183](../adr/0183-third-party-changes-in-forks.md)).
- **Concurrency.** Swift 6 language mode with complete checking. App, worker and CLI targets default to
  `MainActor` isolation; package modules are nonisolated by default. `@unchecked Sendable` needs a comment that says
  how the value is kept safe.
- **Tests.**
  - Use Swift Testing, except in `OSMatesUITests`, which uses XCTest and XCUIAutomation as Apple advises for UI
    tests.
  - Keep `import Testing` out of `OSMatesTesting`: the UI tests link it, and Xcode makes Swift Testing unavailable in
    a UI test bundle. Helpers built on Swift Testing go in `OSMatesExpectations`.
  - Bound every wait and pass a cancel on: a time limit cancels the test, not the tasks and threads it made, and a
    starved pool keeps the limit from firing at all. Wait with `eventually`, or `eventuallyOnThisThread` in a
    synchronous test, for a task the test made with `value(of:within:)`, and for a view's layout or preferences with
    `ViewSettling.settle`, which turns the main run loop until they hold still. `eventually` gives up after 10 s. A
    wait on another process, the file system or a product timer of seconds names a longer `timeout`, and a target
    whose tests queue past 10 s on CI's 3 cores runs 24 tests at a time ([Unit tests](testing.md#unit-tests)). Never
    wait with a hand-written loop of sleeps, which falls through or polls past its own bound, `await task.value`, or a
    fixed number of sleeps or run loop spins. Sleep with `try await Task.sleep`; `try?` swallows the cancel and runs
    on.
  - Give code that waits on time the clock it counts, and move a `ManualClock` in its tests: no test sleeps for an
    answer or checks how long something took by the Mac's clock ([Time in tests](testing.md#time-in-tests)).
  - Run a program of the Mac with `HostTool.run`, which waits through `ChildProcess` and ends the program at its
    limit, never `Process` with `waitUntilExit` or a pipe read.
  - Test new use cases and domain rules with fakes in `Packages/OSMatesKit/Tests`.
  - Add a new unit test target to `UnitTests.xctestplan` in Xcode.
  - Cover behavior that needs a signed build or a VM in `OSMatesIntegrationTests`.
  - Record a platform bug as a `withKnownIssue` canary, not as a skipped test.
- **Untrusted bytes.** Follow [Add or change a target](testing.md#add-or-change-a-target) when a parser changes.
  Device code copies a guest structure once and checks the copy, as `NVMeCommand`, `TRB` and virtqueue descriptors do.
  Check that a guest address and its whole extent lie in RAM before use. Use `addingReportingOverflow` for
  arithmetic on unchecked addresses ([ADR-0103](../adr/0103-fuzzing-parsers-of-untrusted-data.md)).
- **Guest text.** Add each new field the guest fills to `GuestFields`. Follow the
  [guest text boundary](../threat-model.md#guest-text-to-people-and-models) for marking and escaping it.
- **Decisions.** Follow [Architecture decisions](docs.md#architecture-decisions) when a change needs an ADR.

## Errors and logging

Each module defines its own error enumerations, which conform to `CustomStringConvertible`.
APIs across module boundaries use untyped `throws` (SE-0413). Errors that cross processes are `ServiceError`.

Use `os.Logger` with subsystem `com.osmates.OSMates` and one category per process or module.
A worker logs its machine's name, identifier and build when it checks in. The engine logs Hypervisor.framework's
limits at each start, so diagnostics can map processes to machines
([ADR-0100](../adr/0100-shared-diagnostics-archive-for-all-clients.md) point 4).
The input path's phases are `OSSignposter` intervals in category `input-path`
([ADR-0074](../adr/0074-input-lifetime-and-background-windows.md) point 16).

## Library navigation

A view requests navigation through the shared `LibraryNavigation`, then opens the library with
`openWindow(id: OSMatesApp.libraryWindow)`. The library, Machine Settings, Settings and menu bar extra carry it
in their environment ([ADR-0155](../adr/0155-library-window-and-shared-engine.md)).

- `show(.activity, machine:)`, `show(.recordings, machine:)`, `show(.permissions, machine:)` and
  `show(.credentials, machine:)` select an Agents destination filtered to a machine, or all machines with nil. Machine
  Settings > Agents uses the last three.
- `show(machine:in:)` selects a machine's Overview or Snapshots view.
- `showRecording(_:step:)` selects Recordings and pushes the recording. It selects the requested step once the steps load.

A destination applies a request with `take(_:)` once it appears. Requests made while the library is closed wait for it.
The app calls `restore(from:)` once at launch, before any request, to restore the selection, view and inspector.
The library window writes them back to user defaults.

Bind a destination's `.inspector` to `isInspectorShown`. The toolbar's Inspector button and ⌃⌘I toggle that value.
`destinationSearch` is Permissions' search text, used by `PermissionsModel.waiting(_:matching:)` and `groups(matching:)`.
`scope` selects what the window's search field filters. Moving to another scope clears the previous scope's text.
The library model keeps the selection: a machine, or `destination` for another row.

Overview, the Info inspector and a creation's detail are `OSMatesInterface` views over values,
never over the model. `LibraryModel.overviewFacts(of:)` gives a `MachineOverviewFacts`: the row, osmatesd's info,
refresh failure status, screen, SSH connection, disc block and engine actions.
Machine actions use `LibraryHandlers`. App-only actions, including failure buttons, panels, Settings and the drop log,
use `OverviewHandlers`. This lets tests build the views over fixtures.

## Settings navigation

Settings and Machine Settings are one split view: the panes in a sidebar that always shows, with a search field atop it
that finds panes and single settings, and Back and Forward in the toolbar
([ADR-0217](../adr/0217-settings-sidebar-and-search.md), [ADR-0218](../adr/0218-settings-window-toolbar-and-history.md),
[ADR-0219](../adr/0219-machine-settings-sidebar-search-and-history.md)). `SettingsSplitView` in `OSMatesInterface` draws
both; each window gives it its panes, its search, the prefix of its identifiers and its title.

- Settings is a `Window` scene with the id `SettingsNavigation.windowID`. `SettingsWindowView` draws it, titled with the
  pane. The app's `SettingsView` hands it the service's buttons, the terms and privacy links and the notification
  state, and `SettingsCommands` gives Settings… ⌘, and View > Back ⌘[ and Forward ⌘].
- Machine Settings is a `WindowGroup(for: VirtualMachineID.self)` scene, a window per machine. `MachineSettingsView`
  draws it, titled "<machine> Settings" with the pane as the subtitle. The app's `MachineSettingsWindow` holds the
  window's model and navigation.
- An index lists what a window's search finds: `SettingsItem` over `SettingsPane`, and `MachineSettingsItem` over
  `MachineSettingsPane`, both `SettingsIndexEntry`. An entry is a row or a section of a pane, with its title and
  keywords in `OSMatesInterface`'s String Catalog. A row whose label shows the entry's title takes it from `title`.
- What Machine Settings shows depends on the machine. `MachineSettingsPane.isShown(by:)` says which panes it lists and
  `MachineSettingsItem.isShown(by:screen:)` which entries its panes draw; the sidebar and the search take only those.
  A pane's `if` and its entry's case read the same model properties.
- A view marks the setting with `.settingsItem(_:)` on the row, or on the section when the section is the setting, and
  a further section of the same entry with `.settingsItem(member:)`. A section of separate settings marks each row.
  Rows that repeat a toggle per record, as each share's Read Only, take `.settingsRecords()`. `SettingsIndexTests` and
  `MachineSettingsIndexTests` draw each pane in their fixtures' states and fail an entry no pane reports, a toggle,
  picker or labeled row outside an entry, and an entry over two toggles. The machine's test also fails a pane whose
  entries differ from what the predicate shows for its machine, and an entry no fixture shows.
- `SettingsSidebarNavigation` holds a window's pane, query, chosen result, target and history; `SettingsNavigation`
  and `MachineSettingsNavigation` are its two typealiases. A change of pane is a step Back and Forward walk, a request
  from another window or a link included; a result in the pane shown takes the current step. A window starts its
  history when it opens. `SettingsNavigationTests` and `MachineSettingsNavigationTests` hold the rules.
- A view opens Settings with `SettingsNavigation` from the environment and the environment's `openWindow`:
  `show(.account, with: openWindow)` for a pane, `show(.sshByName, with: openWindow)` for a setting, which the pane
  brings into view once it is laid out. Never `openSettings`: the app has no `Settings` scene. The library, Machine
  Settings and Settings carry the navigation in their environment.
- A view opens Machine Settings at a pane with `WindowRequests.requestPane(_:of:)` and
  `openWindow(id: MachineSettingsWindow.id, value:)`; the machine's window, in the worker, opens
  `osmates://machine/<id>/settings?pane=<raw value>`. Each window makes its navigation from the request, else the
  machine's last pane in `MachineSettingsMemory`, else General, the pane every machine shows. A request for a pane the
  machine doesn't show asks for General; a remembered pane, or one Back or Forward returns to, that it doesn't show
  gives way to General with no step.
- The search matches each word of the query against the beginnings of the words of an entry's title, its keywords, the
  words the window adds at run time, such as the agent apps' names and the presets' hosts, and its pane's title.
  `SettingsSearchTests` and `MachineSettingsSearchTests` hold what the words find.
- Nothing hides either sidebar: neither has a toggle, and View > Show Sidebar ⌃⌘S is the app's own, in
  `LibraryCommands`. It toggles the column visibility the window in front publishes with
  `.focusedSceneValue(\.sidebarVisibility, $columns)`, as the library and Acknowledgments do. A new window whose sidebar
  hides publishes its own; never add `SidebarCommands()`, which reaches every window's split view.
- An open Settings window takes `osmates://account` and its sign-in itself, and an open Machine Settings window its
  machine's settings links, with `.handlesExternalEvents(preferring:allowing:)`, and comes forward. Without it SwiftUI
  hands the link to the library window, which comes forward instead. A window that a link opens does the same.

## Project files

Edit the project file in Xcode. Source files need no project change because folders are synchronized and the local
packages are folders of the project ([ADR-0006](../adr/0006-project-structure-and-tooling.md),
[ADR-0038](../adr/0038-xcode-test-plan.md)). A target that links the shared modules links the product `OSMatesCore`.
The app's Embed Frameworks phase embeds `OSMatesCore.framework` for the programs in its bundle, and the UI tests' one a
copy for their runner; no other target embeds it. A new program in the bundle gets `@executable_path` rpaths that reach
`Contents/Frameworks`, a row in `PROGRAMS` in `scripts/release/release.sh`, whose `check_shared_framework` checks them,
and its shared modules in `SharedModuleImportsTests` ([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)).

See also: [Development docs](index.md), [Architecture](../architecture.md), [Writing docs](docs.md), [Testing](testing.md).

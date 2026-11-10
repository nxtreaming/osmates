---
status: proposed
date: 2026-11-01
---

# ADR-0142: Element reads come interactive, as a skeleton or as the changes since a read, within a byte budget a read

## Context

- A read lists every element of a scope, one line and one object each, until 32 KiB of the guest's text fill the
  result ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)); the MCP server cuts it after
  the worker answered. Agents read at nearly every step. Windows' Settings lists 113 to 119 elements in 106 to 161 ms;
  System Settings with Finder behind it in scope `screen` passes the 32 KiB, and the macOS suite finds a window with
  `max_depth` 1 and then reads it by ref. Nothing measures tokens or time per read.
- Every listing gives new refs and the guest matches nothing across trees (ADR-0058 point 8). Its helper keeps the
  last 4096 listed elements, dropping the oldest listing first whatever was used since, and drops every ref 10 minutes
  after the last request or at a new epoch. A ref is stale once its element's role, native type or name changed. Scope
  `element` lists the ref's element again, at depth 0, with a new ref.
- `max_depth` counts listed levels, and every element walked counts toward `max_elements`, listed or not; the walk is
  depth first. A container with nothing to read or do is walked and not listed; its children move up a depth.
- Each source fills one action vocabulary: UI Automation from its patterns, keyboard focusability and ScrollItem; AX
  from its action names and settable attributes. UI Automation's island panes and CoreWindows take the keyboard focus,
  and an element in an AX scroll area may scroll itself into view.
- The MCP server keeps nothing a later call needs ([ADR-0036](0036-mcp-surface.md) point 10), and the CLI is one
  process a command. The machine's worker owns the epoch and keeps the last read's boxes for the pointer. An agent
  session's processes and jobs live in `osmatesd`'s `AgentAccess`, which every connection of the session reaches,
  and each `osmates agent` command is a connection of its own
  ([ADR-0143](0143-agent-commands-share-mcp-sessions.md)); the session's gate refuses
  another session's.
- Token counts depend on the model. Claude's come from `POST /v1/messages/count_tokens`, as an estimate, and models
  from Claude 4.7 count about 30 percent more for the same text. OpenAI publishes tiktoken (MIT) with the o200k_base
  ranks file and its SHA-256. [ADR-0120](0120-mcp-tool-list-size-budget.md) holds `tools/list` in
  bytes for that reason.
- `screen_elements`' description takes 934 of its 1,024 code units; full's `tools/list` took 57,117 of 64,000 bytes in measurements.

## Decision

1. **Where.** On the host, in the machine's worker, from the tree the guest agent already sends; the agent and its
   protocol do not change. A filter in the guest walks the same elements and saves only bytes on vsock. One host
   implementation serves UI Automation, AX and AT-SPI, on a tree the host has already checked. A comparison needs the
   earlier read, which neither the MCP server nor the CLI may keep. `AccessibilityReads` (`OSMatesApplication`) keeps
   a machine's reads and makes a read from a guest tree in two synchronous steps around the guest's call: the first
   holds a copy of the base and the reads' generation, the second compares against that copy and keeps the read only
   if nothing reset the reads meanwhile. `VirtualMachineRunner` and `FakeMachineControl` each own one.
2. **Modes.** `mode` is `full` (the default), `interactive` or `skeleton`; `since` names an earlier read. On the
   command line `--mode` and `--since`. `AccessibilityReadRequest` is a tree request with its mode, or the changes
   since a read with a timeout. One rule set, which both surfaces call with what they were given: `since` takes no
   `scope`, `ref`, depth, element limit, `include_offscreen` or `mode`, since it reads again with the earlier read's;
   a read id is 8 lowercase hex digits; a skeleton's depth is 1 to 99, 3 by default; other depths keep 30.
3. **Interactive.** A read keeps every root, also a denied, unresponsive or blocked window, the element marked
   `focused`, and every element that takes `invoke`, `toggle`, `expand`, `collapse`, `select` or `setValue`, whatever
   its states: a disabled button stays, marked `disabled`. A kept element's depth is the count of its kept ancestors,
   so the read is a preorder, and what is left out moves its kept children up as the walk does for containers.
   `focus` and `scrollIntoView` alone do not count, as panes take the focus and texts in scroll areas scroll. The rule
   reads only the shared vocabulary, so AT-SPI needs nothing of its own. File Explorer's details cells, read-only
   text boxes that take only `focus`, are left out and their row stays: a cell is read, not operated, and keeping
   them would add half to a folder's read. A left-out control that takes only `focus` or `scrollIntoView` and is
   not read-only would change this rule; the recorded trees have none, and CI holds that on every tree.
4. **Skeleton.** The worker asks the guest for one level more than it shows. Each shown element carries `children`,
   the count of its listed children in that read, and refs are the guest's, so `scope` `element` with a shown ref reads
   further, in any mode. The default depth is 3: in Windows' Settings and File Explorer the navigation and the
   content first show as nodes of their own at depth 3, while at depth 2 one container holds both. The guest's
   `depth` truncation is the skeleton's own cut and is not reported; `elements`, `time` and `size` are. An element
   whose children were being walked when the walk stopped keeps its count so far and is marked `cut`, the last listed
   element too, as the host cannot tell a leaf from an element whose first child the walk stopped on; one the guest
   marked cut without listing a child under it, as an unresponsive window, has no count. The walk is depth first, so
   a large region one level below the shown ones can take the element limit before later regions: the read says
   `elements`, and a region reads by ref. File Explorer in a folder of thousands lists only the rows in view, so its
   default skeleton walks 67 elements of 500 and reaches every region.
5. **Read ids.** Every read, a changes read too, has a `read_id`, 8 random lowercase hex digits unique among those
   kept. The worker keeps a machine's last 8 reads: the id, the tree request, the mode, the display size, the elements
   the mode showed and the truncation.
   - A kept changes read holds its elements with the refs the reader holds: the earlier ref of an unchanged element,
     the new ref of a changed or added one. A kept read of a region holds the ref the guest gave the region's element
     in it, so a chain of changes reads of a region never outlives its ref.
   - Reads go when 10 minutes pass with no element request on the machine, as the guest's refs do, at a new epoch,
     when the display changed size since the earlier read, and with the worker.
   - A read of 2000 elements takes under 2 MiB, so a running machine holds under 16 MiB, and under 2 MiB at the
     default 500 elements.
6. **Sessions.** An agent's session compares only with reads it got. `osmatesd` keeps the ids of the reads it
   returned to the session, the last 8 a machine, in `AgentAccess` beside the session's processes and jobs, so
   every `osmates agent` command of the session may name them. Its gate answers any other id as a read no longer
   kept, before the worker is asked, as it refuses another session's process. An MCP session and a command
   session of one client are two sessions. An earlier read holds the screen as it was, perhaps before this
   session's grant or lease. The person's command line and app may name any kept read.
7. **Changes.** A read with `since` reads again with the earlier read's tree request and shows the new tree in its
   mode, then compares the two:
   - Identity is role, native type, name and id, and the app on a root: what keeps a ref valid, and the id.
   - Roots pair by identity, the k-th of a key in the earlier read with the k-th in the new one, whatever their order,
     so a change of window order is no change. The children of each pair pair the same way. One pass, no recursion.
   - An element without a pair in the earlier read is added, listed whole in the new read's preorder with its depth
     and new ref. One without a pair in the new read is removed, listed as the top of each removed subtree with the
     ref the reader holds and the count of the elements under it.
   - A pair whose value, value cut, box, states, actions, app off a root, `cut` or `children` differ is changed, listed
     as it is now with its new ref, its changed fields and their earlier values; a field absent before is named and has
     no value. The rest are unchanged and counted. A box counts: `input_actions` clicks boxes.
   - A renamed element, a label whose text changed and an AX row named by such a text are removed and added, as their
     refs go stale.
   - Both reads' truncation is reported: past a cut, elements may show as added or removed. When the changes outnumber
     the unchanged, as after a scroll, a window move or focus on another window, the text says a read without `since`
     is smaller. A display of another size ends the comparison: the reads of another size are no longer kept.
8. **Results.** An `AccessibilityRead` holds its id, its mode and either the tree in its mode or the changes, never
   both, so `vm elements --json` and `screen_elements` carry the same data. `screen_elements` gives every read
   `read_id` and `mode`, and skeleton elements `children`. A changes read gives `since`; `elements`, the added and
   changed in preorder, each with `change`, a changed one with `fields` and `before`; `removed`, each with `inside`;
   `unchanged`; and `since_truncated` beside `truncated`. Text lines start with `+`, `~` with what it was, or `-` with
   the count inside, the earlier values quoted and escaped as names are. Lines and objects take GuestMarkup's budget
   as before, and a result the budget cut has no `read_id`: a comparison with it would take what the agent never
   received as known and drop changes it never saw. Its text names `interactive` and `skeleton` beside a region
   by ref. `full` stays the default, the one mode that lists everything, though through MCP a full read of File
   Explorer in System32, or of Settings after a search, passes 32 KiB. The command line prints every line. The
   summary names the mode and `read <id>`, and for changes `since <id>: N added, N changed, N removed, N unchanged`;
   a skeleton's line ends with its count of children.
9. **Errors.** A read id this session cannot compare with is `ServiceError.noSuchElementRead`, which says how long
   reads are kept and for whom, and to read again without naming one. A wrong combination is a tool error, or a usage
   error on the command line, from the rule set of point 2.
10. **A budget a read.** `ElementReadBudgetTests` runs `screen_elements` through the MCP server on trees recorded from
    File Explorer and Settings in Windows, and for changes on the trees before and after one action; trees of This PC,
    Notes and System Settings in macOS join them after integration checks. Every recorded tree, an action's after tree too,
    is read in every mode. A read's size is the larger of its text and its structured content as the transport writes
    them, as GuestMarkup charges. Each mode but `full` has one ceiling, `ElementReadRules` beside `ToolSchemaRules`: the
    largest recorded read of that mode and a fifth more, rounded up to a KiB. From the Windows trees: `interactive`
    24,576 bytes (File Explorer in System32, 20,002), `skeleton` 11,264 (the same at depth 3, 9,185), changes 21,504
    (Settings' search in mode `full`, 17,821). The recorded trees of This PC, Notes and System Settings set them
    again before this ADR is accepted; after that only an amendment moves them. The test prints a `::notice` line for
    each window and read, and past a ceiling an `::error` line and fails, as `tools/list` does. Every lean read is also
    held below its window's full read, and the interactive rule, the read-only cells, the default skeleton's regions and
    skeleton counts are held on the same trees. The trees are the guest's as `vm elements --json` printed them, with
    names, serial numbers and addresses replaced.
11. **Tokens.** CI holds bytes: they are exact, the same for every client and model, and need no tokenizer in the
    repository. The measurements keep each result, and a script outside the repository counts its
    o200k_base tokens with tiktoken, offline once its ranks file is fetched and checked; this ADR records the tiktoken
    version, bytes and tokens beside each median. No call to a model provider counts anything.
12. **Surfaces.** `screen_elements` takes `mode` and `since`, and `osmates agent elements` `--mode` and `--since`; the
    tool's description does not grow, and `tools/list` grows by about 750 bytes a form. No tool is added: reading the
    tree is one kind of operation, done one of several ways (ADR-0120 point 5). The pointer cue finds an element by the
    earlier ref an agent kept after a changes read. The guide, the skill and the user guides say to read `interactive`
    to act, `skeleton` to find a region and read it by ref, and with `since` after an action, and that a full read of a
    large window can come cut, without a `read_id`. The trail records the mode and `since` beside the scope, and the
    read's id. A recording keeps no tree for a changes read: its agent received changes, and keeping the new tree would
    keep more than that.
13. **Suite.** The `elements` steps read File Explorer and Settings, and Notes and System Settings, 10 times each in
    every mode and with `since`, each read of changes naming the one before it, and print the elements, bytes and
    medians. They check the interactive rule, a skeleton's child count against a read by ref, an empty change list
    for an unchanged window, the change one action makes (File Explorer selects the C: drive, which the Windows base
    names "Windows (C:)"), an interactive read through MCP compared through the command line with no changes and the
    same lines but for their refs, a command line read refused to the MCP session, and a read id after 8 newer reads.
    A second `osmates agent elements` command compares with the first's read. Each read's JSON and text are kept
    with the run, for the tokens counted offline.
14. **Linux.** Nothing here is per system. AT-SPI fills the same vocabulary, and Linux accessibility support adds a Linux window to the
    steps and the recorded trees.

## Consequences

- An agent acts from an interactive read, finds a region in a skeleton and reads it by ref, and follows an action
  with its changes. CI holds each mode's size on the recorded windows: two now, four after integration checks.
- An interactive read takes as long as a full one; a skeleton walks one level past what it shows, which at depth 3
  took 31 to 42 percent of a full read's time in the guest and 48 to 52 percent through `vm elements` (medians).
- A machine's worker holds up to 8 reads, under 16 MiB.
- Unchanged elements keep their earlier refs while the guest holds that listing; once it drops it, a ref fails as
  stale and the agent reads again. A changed or added element comes with a new ref.
- A label whose text changed shows as removed and added; a scroll, a move or focus on another window changes most of
  a read.
- A result the 32 KiB budget cut cannot be compared with; the agent reads interactive, or a skeleton and a region by
  ref.
- One per-mode ceiling is set by the largest window, so a small window's growth shows in its notice line and in
  the lean-below-full check before it reaches an error.
- A session cannot compare with another session's read, nor with its own after `osmatesd` restarts.
- A recording shows a changes read's step by its screens, not its changes.
- `screen_elements` grows by about 750 bytes in each form of `tools/list`.
- The recorded trees age with guest updates and are recorded again with the probes' steps.
- Linux machines get the modes with AT-SPI support.

## Alternatives

- The filter, the skeleton or the comparison in the guest agent: the same walk, a second implementation per source,
  and new fields to check from an untrusted guest.
- Child counts from the system, such as `AXUIElementGetAttributeValueCount` or a UI Automation search of children:
  they count unlisted containers, rows out of view and other roots' windows, so a read by ref would list another
  number, and each source's protocol would change.
- A tool for each mode: one kind of operation, and three definitions cost more than two parameters.
- Keeping reads in the MCP server, against ADR-0036 point 10 and out of the CLI's reach, or in `osmatesd`, apart from
  the epoch and the refs' life, which are the worker's.
- Read ids any session may name: a read holds the screen as it was, which another session may not have been allowed
  to see.
- A changes read that also returns the whole new tree: the command line's JSON would be larger than a full read and
  differ from what MCP shows.
- The frame id or the epoch as a read's name: many reads share a frame, and an epoch spans a connection.
- `difference(from:)` with `inferringMoves()`: an edit script over ordered lists pairs a moved element only when its
  key is removed and inserted once, while windows change order; pairing by key in order is linear and pairs them all.
- Pairing what is left by role and position without the name: a deleted file and a new one would show as a rename,
  and the guest holds a renamed element's ref stale anyway.
- Leaving boxes out of the comparison, or listing moves apart: a box that moved clicks the wrong place, and the
  comparison names elements added, removed or changed.
- Keeping named containers in an interactive read: the skeleton shows the structure, and a region reads by ref.
- Keeping `focus` with a control role in an interactive read: File Explorer's read-only cells would add half to a
  folder's read, for values a full read gives.
- A default skeleton depth of 2: Settings and File Explorer keep navigation and content in one node there.
- `interactive` as the default mode: it leaves out the labels and texts an agent reads.
- Read ids in each connection's gate: an `osmates agent` command is a connection, so the next command could not
  compare.
- A tokenizer in the tests, or Anthropic's token counting: a vocabulary in the repository or a network call per
  count, for numbers that differ by model.
- A time ceiling in CI: no guest runs there; the suite prints the medians.
- Fewer fields a lean element: one element for every mode and schema.

## Measurements

Measured on 2026-11-02 on a clone of the Windows base at 2880 x 1800 and 200 %, Debug build;
tiktoken 0.9.0 with o200k_base. Bytes are the larger of the text and the structured content, as GuestMarkup
charges; tokens are text / structured content; times are medians of 10 reads in the guest and through `vm
elements`. A changes read takes its base's walk.

| Window, read | Elements | Bytes | Tokens | Guest ms | CLI ms |
|---|---|---|---|---|---|
| Settings, full | 119 | 21,814 | 3,603 / 6,246 | 122 | 208 |
| Settings, interactive | 43 | 8,468 | 1,481 / 2,406 | 122 | 208 |
| Settings, skeleton | 16 | 3,132 | 589 / 936 | 38 | 108 |
| Settings, since, unchanged | 0 | 245 | 94 / 81 | 122 | 208 |
| Settings after a search, since, full | 80 added, 1 changed | 17,821 | 2,873 / 4,771 | | |
| Settings after a search, since, interactive | 27 added, 1 changed | 6,263 | 1,099 / 1,721 | | |
| Settings after a search, since, skeleton | 5 added, 2 changed | 2,075 | 426 / 598 | | |
| File Explorer in System32, full | 177 | 35,526 | 6,972 / 11,029 | 226 | 340 |
| File Explorer in System32, interactive | 96 | 20,002 | 3,773 / 5,940 | 226 | 340 |
| File Explorer in System32, skeleton | 45 | 9,185 | 1,697 / 2,715 | 96 | 163 |
| File Explorer in System32, since, unchanged (offline: through MCP its full read is cut and has no `read_id`) | 0 | 245 | 94 / 81 | 226 | 340 |

Through `osmates mcp`, one call each: Settings' full read 285 ms, depth 4 53 ms; File Explorer's full read 456 ms,
cut at 32 KiB with 163 of 177 shown, depth 4 140 ms. Two reads in a row pair whole on both windows. Integration checks add This PC, Notes and System Settings.

`ElementReadBudgetTests` renders the recorded trees through the MCP server within 4 bytes of the probe's offline
rendering: Settings interactive 8,464, skeleton 3,128; Settings after a search interactive 13,712, skeleton 4,316;
File Explorer in System32 interactive 19,998, skeleton 9,181; the changes across Settings' search 17,818 in mode
`full`, 6,259 in `interactive` and 2,071 in `skeleton`. `tools/list` is 58,067 of 64,000 bytes for `full` and 15,346
for `read-only`, `screen_elements` 3,229 of 8,000.

## Amendments

- This decision changes points 8, 10 and 12 of [ADR-0058](0058-windows-accessibility-tree.md): the guest's methods and refs do not change;
  the host compares two reads by role, native type, name and id to list what changed, never to name an element; the
  machine's worker keeps its last 8 reads and answers interactive, skeleton and changes reads, each with a
  `read_id`; `screen_elements` takes `mode` and `since`, and `osmates vm elements` and `osmates agent elements`
  `--mode` and `--since`;
- This decision changes point 11 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md):
  an agent compares only with element reads its own session got;
- This decision changes point 6 of [ADR-0101](0101-recording-and-exporting-agent-sessions.md): a recording keeps the tree
  of a read in its mode, and none for a read with `since`;
- This decision changes point 7 of [ADR-0143](0143-agent-commands-share-mcp-sessions.md): what
  `osmatesd` holds for a session includes the ids of the element reads it got, beside its processes and jobs.

- Amended by [ADR-0169](0169-api-shapes-before-version-one.md) on 2026-11-10: `screen_elements` gives `readId`,
  `sinceTruncated`, `valueCut`, and `elapsed` in milliseconds; `since` keeps its name.

Tests: `IntegrationTests.Windows`, `IntegrationTests.MacOS`, `IntegrationTests.AgentCommandLine.windowsElementsClipboardAndSignIn`, `AccessibilityReadTests`, `AccessibilityReadsTests`, `AgentGateTests`, `AgentGateSessionTests.aReadOneCommandGotIsTheNextOnes`, `AgentAccessTests.aSessionKeepsItsLastEightReadsAMachine`, `AgentCommandLineTests`, `VirtualMachineRunnerAccessibilityTests`, `ElementToolsTests`, `ElementReadBudgetTests`, `ToolSchemaTests`, `MCPStaticSurfaceTests`, `DaemonRequestRecordingTests.aLeanReadRecordsItsTreeAndChangesNone`, `DaemonRequestAuditTests.aTreeRequestRecordsModeSinceAndTheReadsID`, `ServiceErrorCodesTests`, `ServiceWordsScanTests`, `ExplanationTextTests.everyCaseIsSampled`, `GuestAgentFuzzTests`, `agent-replies`, `AgentGateTests.aSessionComparesOnlyWithItsOwnReads`, `AgentCommandLineTests.everyTypedCommandBuildsItsToolsArguments`, `AgentCommandLineTests.theJSONIsTheStructuredContent`, `VirtualMachineRunnerAccessibilityTests.aSkeletonAsksTheGuestOneLevelMore`, `VirtualMachineRunnerAccessibilityTests.changesReadAgainWithTheBasesRequest`, `VirtualMachineRunnerAccessibilityTests.aNewConnectionDropsTheReads`, `VirtualMachineRunnerAccessibilityTests.anActKeepsTheReadsAsTheGuestsRefs`, `VirtualMachineRunnerAccessibilityTests.aResizeDuringAChangesReadReadsOnceMore`, `VirtualMachineRunnerAccessibilityTests.pointerBoxesComeFromTheWholeListing`, `VirtualMachineRunnerAccessibilityTests.pointerBoxesKeepTheRefsAChangesReadDidNotList`, `ElementToolsTests.listsInteractiveElementsAmongThemselves`, `ElementToolsTests.aSkeletonCountsChildrenAndItsRefsReadFurther`, `ElementToolsTests.sinceListsOnlyTheChanges`, `ElementToolsTests.sinceTakesNoScopeOrLimits`, `ElementToolsTests.sinceSaysWhereTheEarlierReadStopped`, `ElementToolsTests.aReadNoLongerKeptSaysToReadAgain`, `ElementToolsTests.resultsCarryReadIDAndMode`, `ElementToolsTests.aCutResultHasNoReadID`, `ElementToolsTests.aChangeCutByTheBudgetIsNotLost`, `ElementToolsTests.beforeValuesAreEscapedAsNames`, `ElementReadBudgetTests.eachReadFitsItsBudget`, `ElementReadBudgetTests.theChangesAcrossAnActionFitTheirBudget`, `ElementReadBudgetTests.leanReadsAreSmallerThanTheWholeTree`, `ElementReadBudgetTests.anUnchangedWindowHasNoChanges`, `ElementReadBudgetTests.interactiveOfRecordedWindowsKeepsOnlyTheRule`, `ElementReadBudgetTests.aLeftOutControlIsAReadOnlyCell`, `ElementReadBudgetTests.theDefaultSkeletonShowsNavigationAndContent`, `ElementReadBudgetTests.skeletonsOfRecordedWindowsCountEveryShownParent`, `MCPStaticSurfaceTests.toolsListFitsItsBudget`, `MCPStaticSurfaceTests.toolsListIsTheSameWhateverTheGuestSays`, `elements`, `mode`, `since`.

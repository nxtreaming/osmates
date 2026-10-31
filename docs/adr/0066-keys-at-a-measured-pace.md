# ADR-0066: Keys reach the guest at a measured pace

- Status: accepted. Roadmap FX-35 and FX-01. Amends point 4 of [ADR-0011](0011-display-capture-and-input.md): every
  change of the keyboard's state takes a turn a key interval after the turn before, where a keystroke went whole with
  1 ms after it. Amends point 6 of [ADR-0020](0020-hypervisor-devices.md) and points 6 and 8 of
  [ADR-0059](0059-usb-remote-wakeup.md) as roadmap FX-33 left them: the keyboard's next report waits until the guest
  took the one before and for its slot, a key interval after the slot before, within the request's keyboard budget,
  and a keyboard the guest reads is waited for without the 100 ms memo. Amends point 4 of
  [ADR-0035](0035-frames-events-and-input.md): text holds Shift across characters in a row that need it, a request or
  an MCP call types for at most 30 seconds, and auto pastes text that would take longer. Amends point 5 of
  [ADR-0048](0048-the-machine-window.md): the person's keys share the agents' pace. Amends point 1 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md): the step `typing` follows `keyboard-wake`, 46 steps in all.
  Amends the first consequence of [ADR-0031](0031-jobs.md): on the engine a typing call can hold its client up to its
  keyboard budget, 39.5 s at most. Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) keeps the reports that
  wait in the keyboard's and the tablet's queues in a snapshot's memory.
  Points 7 and 8 are amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a cancelled drag on
  Virtualization.framework leaves its button down for the canceller, and a request or a call that moves the pointer
  counts 3 seconds more within its 30.
  Points 8 and 9 are amended by
  [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md):
  the worker checks the 30 seconds on text mapped to the guest's layout, and `auto` pastes what that layout cannot type.
- Date: 2026-10-20
- Evidence: `TypingTests` (`typingHoldsShiftAcrossARun`, `typingDurationCountsEveryKeyChange`,
  `aRequestTypesForAtMostThirtySeconds`, `theKeyboardBudgetIsFiveQuartersAndTwoSeconds`,
  `typingPartsStayWithinTheBound`, `autoTypesWhatFitsAndPastesTheRest`,
  `aTwentyCharacterTextTypesInUnderSevenTenthsOfASecond`, `aThousandCharactersFitOneRequest`), `USBInputTests`
  (`keyboardReportsReachTheGuestAKeyIntervalApart`, `aLateTakeMovesTheSlotsOn`, `theGuestsDelaysDoNotAddUp`,
  `aGuestThatTakesNothingGetsItsReportsAtThePace`, `aGuestHeldMidTextGetsItsKeysInOrder`,
  `aGuestThatStopsMidTextEndsTypingAtItsBudget`, `typesMoreThanTheQueueHoldsWithoutLosingAReport`,
  `aSlowGuestStopsTypingAtItsBudget`, `typingStopsAtTheNextKeyChangeWhenCancelled`, `aCancelledWaitEndsAtOnce`,
  `thePersonsKeysKeepThePace`), `XHCITests.keyboardReportsKeepThePaceOnTheGuestsCounter`, `InputSynthesizerTests`
  (`keepsTheKeyboardPace`, `theViewsTimeDoesNotAddUp`, `anAgentWaitsForThePersonsLastKey`,
  `aPersonAndAnAgentStartingInOneTurnStayAPaceApart`, `typingStopsAtTheNextKeyChangeWhenCancelled`),
  `PersonInputTests.keysGoInOrderOnePerTurn`, `VirtualMachineSupervisorTests.refusesARequestThatTypesTooLong`,
  `VirtualMachineToolboxTests` (`autoPastesTextThatWouldTypeForMoreThanThirtySeconds`,
  `refusesKeysThatWouldTypeForMoreThanThirtySeconds`, `aCallTypesForAtMostThirtySeconds`,
  `heldKeysAndModifiersCountTowardTheBound`, `aMalformedActionPerformsNone`), `SeededTextTests`; the `typing` step of
  `IntegrationTests.Windows`; `IntegrationTests.DisplayControl` with the slow reader (`longTextArrivesWholeAndInOrder`,
  `keysSendLongerTextInParts`); `IntegrationTests.HypervisorEngine.reportsISOAndJISKeysToUbuntu`.
  - On clones of `winbase-dd8add0` (Windows 11 Pro 26H2 build 26300.9457, made from roadmap FX-26's answer file
    before it merged), the `typing` step passed 8 of 8 in three runs that started at host load 8 or less, each trial
    in 24.95 to 25.30 s, and in six runs at host load 14 to 136, each trial in 24.99 to 27.80 s. Notepad was
    11.2605.34.0, and 11.2607.14.0 once it had updated itself. With the pace at 5 ms instead, `vm type --method keys`
    put 1000 characters into Notepad exact 8 of 8 times, in a median of 12.7 s.
  - With main's build and Spell check off the step passed 8 of 8 on such a clone, each trial in 6.1 to 7.6 s at host
    load 90 to 102. With the spell checker off Notepad keeps up with main's pace too, so the step does not fail on
    main; what main breaks shows in Notepad's defaults below and in the Linux readers.
  - `vm type` into Notepad, median of 10, all exact: `Hello, World 2026-10` 0.52 s, `IeuS3Tk02ZY6BWzhlsoE` 0.60 s and
    92 characters 2.41 s, where main's build took 0.15, 0.16 and 0.60 s. Into a library Ubuntu 26.04.1 machine on
    Virtualization.framework: 0.45, 0.53 and 2.28 s, where main's build took 0.07, 0.07 and 0.21 s.
  - The test guest's slow reader, which reads every 40 ms, reported SYN_DROPPED 39 times for DisplayControl's
    950-character line with main's build, typed in 1.9 s, and keys were missing. With this change the line took
    20.2 s and the reader reported none. Ubuntu on the engine took the line in 20.2 s, every key down and up in
    order, with no dropped events. `vm type --method keys` sent 1425 characters in two parts in 30.4 s.
  - On the library Ubuntu machine a reader of the keyboard's evdev device got 1000 characters through
    `vm type --method keys` exact 2 of 2 times in 25.0 s, every key down and up in order, with no SYN_DROPPED. Main's
    build typed them in 1.9 s, also exact: a reader that keeps reading keeps up with either pace.
  - A probe on a clone of `winbase-b53f485` (Windows 11 Pro 26H2 build 26300.9457, Notepad 11.2605.34.0, 4 vCPUs,
    Spell check and Autocorrect on as Notepad ships) fed Notepad 1000 printable characters through `SendInput` from the
    user's desktop, one key change at a time with a high-resolution timer between changes. With Notepad's defaults no
    pace up to 30 ms was exact every time: at 1 ms 4 to 134 keys of 1000 were lost and 36 to 45% of the characters had
    the wrong Shift; at 10 ms 4 of 12 trials were exact, and the others lost 0 to 2 keys with under 1% on the wrong
    Shift; at 30 ms 18 of 21 trials of seven strings were exact. Notepad's threshold was not found: above 30 ms, or
    none. Into a document of 5000 characters in lines of 80, 10 ms lost 7 to 12 keys. Letters and digits alone arrived
    exact at 1 ms. With Autocorrect off and Spell check on, 1 ms was exact 0 of 4 times and 10 ms 3 of 8. With both
    off, 1000 characters arrived exact 12 of 12 times at 10 ms, 4 of 4 at 3 and 5 ms, and 3 of 3 at 1 ms.
  - An earlier build of this change, whose pace counted each interval from the guest's take, typed 16 of 16 trials of
    the step exact at host load 110 to 1021, but each in 28.8 to 33.1 s, 7 of them over 30 s: a change took 11.5 to
    13.3 ms where 10 are counted, as each take's delay added to the interval after it. That is why the pace keeps
    slots (decision 1).
  - `IntegrationTests.MacOS`'s Terminal check, written for this change, was not run: no macOS machine was at hand.

## Context

Roadmap FX-33 made the engine's xHCI controller move one TD per service interval, so a long string reaches Windows
one report per millisecond. Windows' input stack takes every key: on a Windows 11 clone a low-level keyboard hook saw
2996 of 2996 events in order, and a WinForms text box got 1000 of 1000 characters. Notepad did not. Strings of 1000
random printable characters arrived as 946 to 983 characters, keys lost in runs of 1 to 11, and about 30% of the
characters on the wrong side of Shift, both ways. Calls of 100 characters, and calls of 20 half a second apart, did the
same. A 92-character string of letters, digits, `_`, `-` and `#` arrived exact 10 times of 10.

The probe in the evidence found the cause: Notepad's spell checker, on by default. With it off, Notepad took every
key at any pace measured, 1 ms included. With it on, no pace up to 30 ms was safe, and 1000 characters at 30 ms take
about 77 seconds. Slower keys still help: from 4 to 134 keys lost of 1000 at 1 ms to 0 to 2 at 10 ms.

Other readers have limits of their own:

- Linux gives each reader of an input device a ring of 64 events for a keyboard (`evdev.c`), which holds 63 unread.
  A USB key change is three events, so at one change a millisecond a reader that stalls 21 ms loses events and reads
  SYN_DROPPED. FX-01's lost 11 presses were one such overflow of `evtest` in the test guest, which the test's parser
  hid.
- Virtualization.framework's view passes key events on from the run loop and loses part of a burst sent in one turn
  (ADR-0011). Agents' keystrokes went whole each turn, 1 ms apart.

A USB keyboard reports at most once per poll interval, and a person types a few keys a second. HID 1.11's example
keyboard asks for 10 ms, which Windows and Linux poll every 8 ms. Nothing bounded typing either: a request could
type for minutes, after its client gave up, where ADR-0031 keeps a call under 30 seconds.

## Decision

1. **One pace.** The keyboard changes state, a modifier or a key going down or up, once per
   `InputAction.keyInterval`, on a schedule: each change has a slot a key interval after the slot before and never
   before now. A change late for its slot moves the slots on, without a burst to catch up, and a delay within the
   interval costs nothing, so the guest's and the host's delays do not add up. A caller's change comes at least a key
   interval after the one two before it, so no three fall within one interval. It holds on both engines, for every
   guest system, and for agents' keys and the person's alike. Pointer devices are not paced.
2. **Its value.** 10 ms. At 10 ms a Linux reader may stall about 200 ms while the guest keeps the pace, 1000
   printable characters fit one request, and Notepad with its defaults lost 0 to 2 keys of 1000. No pace fixes
   Notepad's spell checker: 30 ms still lost keys, and 1000 characters would take 77 seconds, past the bound. The
   domain keeps the number.
3. **The engine.** The keyboard's next report waits until the guest took the one before and for its slot. While the
   guest reads, at most one keyboard report waits. A keyboard the guest has taken from since its reset and has not
   suspended is waited for until its take, within the request's budget: a guest that stops in the middle of a text,
   held for a snapshot, paused or busy, gets the rest in order or the request stops at its budget. FX-33's memo,
   which stops waiting after 100 ms without a take, stays for a keyboard the guest never read, as one without a
   driver, and for a suspended one; there a guest that takes none still gets its waiting reports a slot apart. The
   wait for the other device and the 1 second while a port wakes stay. The endpoints keep a 1 ms interval: with a
   longer one the guest's rounding would set the pace.
4. **The budget.** On the engine a key goes down only while the request's keyboard time, spent in the pace and in
   waits for the guest to take the keyboard's reports, is within five quarters of its counted time plus 2 seconds.
   Past it typing stops with an error naming the presses that went, and the held modifiers go up; key-ups always go.
   A guest that takes keys slowly, or is held for longer than the budget, cannot hold a call for minutes.
   Virtualization.framework's devices tell nothing of the guest, so its keyboard time is the pace.
5. **Virtualization.framework.** `InputState` hands out the keyboard's turns: each a key interval after the turn
   before and never before now, and at least 1 ms after the change before, the sleep that ADR-0011 found lets the view
   deliver every key. Agents' input and the person's both take one before they wait, so no two changes share one and
   the view gets one change per turn of the run loop. A change after a quiet keyboard goes at once. Moving between the
   keyboard and the pointer still waits 50 ms; the person's pointer events no longer wait 1 ms for each other.
6. **Runs.** Characters in a row that need the same modifiers share one press of them, as a person holds Shift for
   capitals. A modifier the caller already holds stays held. 1000 printable characters are at most 3000 key changes,
   30 seconds, which a guest that keeps up takes in that time.
7. **Cancellation.** A cancelled task stops at the next key change and leaves what is down for its canceller to let
   up, as a takeover does. Other errors let the run's modifiers up before they end the action. On
   Virtualization.framework a cancelled drag still lets its button up, with its modifiers left down, until roadmap
   UI-13 aligns the pointer path.
8. **The bound.** A request types for at most 30 seconds: its key changes, counted from its runs, presses, key downs
   and ups, the modifiers of clicks, drags and scrolls and a paste's shortcut, times `keyInterval`. `osmatesd` refuses
   a longer one before anything is typed. An MCP call reads all its actions and adds up their steps first; one it
   cannot read, or a sum over the bound, fails the call with nothing performed. The window's keys and signing in are
   not bounded. On the engine a guest slower than the pace stretches a request up to its keyboard budget, 39.5 s for
   the longest.
9. **auto and parts.** auto types text a US layout can type, with what follows it, within the bound and pastes the
   rest. `vm type --method keys` sends longer text in parts within the bound, one request after another; Control-C
   stops it after the part in flight. A part that starts within a run presses its modifiers again. MCP's `type_text`
   with keys refuses text over the bound.
10. **Tests.** The Windows suite's `typing` step turns Notepad's Spell check off through its Settings page, then types
    1000 printable characters into Notepad four times through `vm type` and four times through MCP's `type_text`,
    each within 30 seconds and exact. The texts come from `SeededText`, the probe's seeds 3501 and 3502. The Linux
    test guest's `osmates.slowreader` reads each input device every 40 ms and reports SYN_DROPPED, which it does at
    the old pace. DisplayControl types its line ten times in one request, and fifteen times, over the bound, through
    `vm type --method keys` in two parts.

Not chosen:

- A pace slow enough for Notepad's spell checker: none up to 30 ms was, and 30 ms puts 1000 characters past the bound.
- Leaving short text fast: Notepad lost keys in calls of 20 characters at 1 ms, and Linux readers do not care how
  long a call is.
- A pace per guest system: the readers measured need intervals of the same order and nothing measured needs another
  value; one value keeps the bound, auto and the person's keys the same on every machine.
- Counting each interval from the guest's take, or from the change before: each delay adds to the interval after it,
  and 1000 characters took up to 33 s on a busy host. A latency allowance in the counted time would put 1000
  characters past the bound and still not hold on a busy host.
- A 10 ms poll interval on the engine's keyboard: Windows and Linux would poll it every 8 ms, the guest would set the
  pace, and Virtualization.framework would have none.
- Turning Notepad's spell check off in the product, or typing through the guest agent: the first changes the person's
  settings for one app, the second is paste by another name and does not drive the keyboard. The test turns it off on
  its own clone.
- A wall-clock deadline for the whole request: drags and scrolls, which the bound does not count, would trip it.
- Leaving the person's keys unpaced: the person's and an agent's changes could come 1 ms apart, and ADR-0048 already
  paces the person as agents.

## Consequences

- Typing is slower: 1000 printable characters count 25 s, where main's build took 4.6 to 5.2 s at host load 8 to 25
  (roadmap FX-33) and they arrived broken in Notepad with its defaults; 20 characters take about half a second, where
  they took 0.15 s.
- A change after a late one can come sooner than a key interval after it, as the slots do not move back; the guest
  never gets three within one interval.
- On the engine a guest slower than the pace, or held, stretches a request up to its keyboard budget, past ADR-0031's
  30 seconds. The `typing` step's 30 s a trial needs a quiet host.
- Notepad with its spell checker on still loses a key now and then in long text; paste does not.
- The input turn is held while typing, on the engine up to the request's keyboard budget, 39.5 s for the longest
  request; the person's keys and other callers wait for it there.
- A person's changes less than 10 ms apart, as in a chord, reach the guest up to 10 ms later.
- On Virtualization.framework the person's keys and an agent's text can interleave until the takeover of roadmap
  UI-13 lands; the person's keys then carry Shift while an agent's run holds it, as they carry the modifiers of an
  agent's click.
- auto pastes text that would type for more than 30 seconds. Linux has no paste yet, so auto refuses such text there,
  and `vm type --method keys` types it in parts.
- On Virtualization.framework the turns run on the main thread: one that stalls past a turn moves the turns on, and
  the next change still waits 1 ms after the change before. The person's and an agent's turns that a stall passed go
  1 ms apart.
- Notepad comes from the Store and changes. The step prints its version and the host load; a new base measures again.

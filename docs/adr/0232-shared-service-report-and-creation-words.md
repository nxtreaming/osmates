---
status: accepted
date: 2026-12-05
---

# ADR-0232: The background service, the report switches and a creation's progress are worded once, and the library names each service problem with its next step

## Context

- While osmatesd couldn't serve it, the library said "OSMates Isn't Running" whatever the cause: turned off in
  Settings, waiting for approval in Login Items, refused by macOS, missing from the bundle, or on and silent. The app
  was running; the background service was not. Permissions, Credentials and Machine Settings used the same title, and
  a machine's Snapshots "OSMates Is Not Running".
- The description was `BackgroundServiceProblem`'s explanation, or the library's own "Register OSMates' background
  service, which runs your machines while this window is closed.", which the welcome said as "while OSMates is
  closed". The buttons were Register, Unregister… and the status Not registered: launchd's words, not the person's.
- A bundle without the service's property list said "Download OSMates again." with no way to the download. A silent
  service offered Try Again, and Collect Diagnostics… only from the Help menu.
- The welcome showed the report switches without what each sends, and asked beta testers in its own words; Settings >
  Privacy had the details and what reports never hold.
- The creation detail labelled its bar with the row's status word, "Downloading 34%", without the bytes.
- The first-run redesign approved on 2026-12-05 puts the background service, the report switches and a creation's
  progress on the welcome window's pages, and asks that the welcome, the library and Settings say each of them alike.
- A copy on a disk image or translocated asks to be moved in an alert before any window and quits
  ([ADR-0213](0213-drag-to-install-disk-image.md)), so no window shows a read-only volume's problem.

## Decision

1. **The state.** `BackgroundServiceState` in `OSMatesPresentation` reads the agent's status, the last registration's
   failure and the library's connection problem, the failure winning over a status macOS has not changed yet:
   `running`, `off` (never turned on for this account, or turned off), `waitingForApproval`,
   `didNotStart(LaunchAgentError)`, `missingFromApp`, and `notResponding(Explanation)` while the agent is on and
   osmatesd doesn't answer. `ServiceRegistration.state(connectionProblem:)` gives it. It has no read-only volume.
   `BackgroundServiceProblem` stays as `--register-daemon` and the App Intents word the same causes
   ([ADR-0106](0106-first-launch-setup-and-machine-creation.md), [ADR-0180](0180-app-intents-for-library-machines.md)).
2. **The words.** `BackgroundServiceWords` in `OSMatesInterface`, with no "register" and no "osmatesd":

   | State | Title | Words | Buttons |
   |---|---|---|---|
   | Off | Background Service Is Off | OSMates runs machines in its background service. Turn it on to use them. | Turn On |
   | Waiting for approval | Allow OSMates in System Settings | macOS keeps OSMates' background service off until you allow it. In Login Items & Extensions, turn on OSMates under App Background Activity, then come back to this window. | Open Login Items Settings… |
   | Didn't start | Background Service Didn't Start | macOS's reason; "macOS was still turning it off. Try again in a moment." when launchd still removes the job a Turn Off ended | Try Again |
   | Missing from the app | OSMates Is Missing a Part | This copy lacks its background service. Download OSMates again. | Open Download Page… |
   | Not responding | Background Service Isn't Responding | the connection's own words | Collect Diagnostics…, Try Again |

   Settings > General's Status row reads On, Off, Waiting for your approval, Didn't start, Missing from this copy or
   Not responding. Its footer says what the service is for, in the words the welcome window's service page takes:
   "Your machines run in OSMates' background service, so they keep running when you close OSMates' windows or quit
   it."
3. **The buttons.** `BackgroundServiceAction` lists each state's buttons, the next step last. The app performs them
   through `BackgroundServiceHandlers` in the environment, which `performsBackgroundServiceActions()` sets on the
   library window and the Settings window: Turn On and the first Try Again register, with the 10-second retry of
   ADR-0106; Open Login Items Settings… opens the pane; Open Download Page… opens osmates.com's download page
   ([ADR-0230](0230-releases-built-and-hosted-on-github.md) point 13); the second Try Again loads the library again;
   Collect Diagnostics… opens the library's diagnostics sheet, as Help > Collect Diagnostics… does. Turn On and Try
   Again wait while a registration runs. The library's shell, the welcome and Settings take no view of buttons from the
   app.
4. **Where they show.**
   - The library's detail: a `ContentUnavailableView` with the state's title, symbol and words, the file waiting for
     the creator under them ("“debian-13.iso” opens in the creator once the background service answers.",
     [ADR-0122](0122-file-opening-selects-machine-creator.md)), and its buttons at `.controlSize(.extraLarge)`, the
     last `.glassProminent` and the others `.glass` ([ADR-0231](0231-current-macos-design-language.md)).
   - Permissions' and Credentials' failed load, a machine's Snapshots that can't load, and Machine Settings before
     its first load show the not-responding state; Permissions and Credentials keep their own Try Again, and Snapshots
     and Machine Settings, which read again by themselves, have no button. Machine Settings' notice says "OSMates'
     background service isn't responding, so these settings are the last it gave, and they can't change until it
     answers again."
   - Settings > General: the Status row, the state's words with its symbol while it needs the person, its buttons,
     and Turn Off… while the agent is on, which asks "Turn off the background service?" and says that no machine can
     start until the person turns it on again there. A refused Turn Off says "macOS didn't turn it off:" with macOS's
     reason while the agent stays on, answering or not.
   - The welcome's Background Service section takes the state's title as its header, its words and its buttons. The
     update's pending view names Open Login Items Settings… the same way.
5. **The report switches.** `ReportWords` holds each switch's title and what it sends, that reports go only once
   turned on, what they never hold, that turning a switch off deletes what wasn't sent, the beta's request ("Beta
   testers: please send crash reports, so every crash you run into can be fixed."), a build without reports and a
   switch an organization turned off. Settings > Privacy and the welcome take them from there
   ([ADR-0126](0126-optional-crash-reports-and-usage-statistics.md)).
6. **A creation's progress.** `CreationWords` words a step as a sentence: the bytes where the step counts them
   ("Downloading 210 MB of 634 MB"), else its percent ("Installing the desktop, 40%"), then the time left where it was
   measured ("about 3 minutes left", "less than a minute left"), or when a step that can't tell began ("Installing
   Windows, started 4 minutes ago"); a download with no bytes for a while reads "Waiting for the network". The status
   line puts the name first ("“ubuntu”: …"), and says "“ubuntu” is ready." and "“ubuntu” couldn't be created.". The
   library's creation detail labels its bar with the sentence and "Started 4 minutes ago" beside it. The library's
   row keeps its shorter status word, which starts the sentence beside it: "Installing the Desktop 40%" over
   "Installing the desktop, 40%", "Expanding" over "Expanding the image", "Starting macOS" over "Starting macOS for
   the first time". These replace the rows' "Setting Up the Desktop", "Unpacking", "First Start" and "Installing the
   Agent".

## Consequences

- Each problem reads as what it is, with the button that fixes it: a missing service leads to the download, and a
  silent one to diagnostics.
- The background service's words never say register; launchd's words stay in `--register-daemon` and the command
  line. Machine Settings' Power pane still offers Register for the login item, which this decision doesn't word.
- A word changes in one place for every surface, and tests hold each one.
- The welcome window of the first-run redesign takes the state, the words and the buttons as they are. Measuring the
  time left and a stalled download is its engine's.
- The empty state's New Machine… keeps its system button until the first-run redesign adds Get Started… beside it.

## Alternatives

- One title, "OSMates Isn't Running", with the explanation: it says the app isn't running while it is, and the title
  tells no problem from another.
- Adding off and not responding to `BackgroundServiceProblem`: `--register-daemon` and the App Intents read no problem
  as the person's choice, and osmatesd's silence is the library's to see, not launchd's.
- The app giving each shell its buttons as a view, as before: every shell carried a generic parameter for it, and the
  screenshot fixtures drew stand-in buttons with other words.
- Keeping Unregister…: the welcome, the library and the guide say turn it on and off.
- Open Login Items Settings without an ellipsis, as the alerts' recovery action reads: the button opens System
  Settings, where the person still has to act. The App Intents keep the recovery action's title, since a dialog's
  choice takes none.
- Regular buttons in the library's states, as the empty state still has: ADR-0231 asks extra-large controls of empty
  and unavailable states, with style marking the next step.

# Report a problem

During the private beta, report problems in the `#osmates-feedback` forum on Discord. Every tester can read the forum, so don't attach a diagnostics archive there: keep it on your Mac until we ask for it in your post, and we'll say how to send it privately. The archive holds what we ask for first: OSMates' logs, crash and panic reports, and versions. It's one zip of text files, at most 20 MiB.

## Collect diagnostics in the app

Choose Help > Collect Diagnostics…. The library window comes forward with a sheet:

- Machine: the machine the problem is about, the selected one by default, or None.
- Logs from: how far back logs go, from the last hour to the last 7 days. The last 24 hours by default.
- What Goes In: a switch for each part, with what it holds. A part that can't be read says why.
- Hide personal details, on by default.
- Never in the Archive: what OSMates leaves out whatever you choose.

Choose Save… and where the archive goes. Collecting takes up to a few minutes and shows each step; Cancel stops it and writes nothing. Once it's saved, the sheet shows the file's name and size, and what was left out, if anything. Show in Finder takes you to the file, and Done closes the sheet. When OSMates can't write the file, it says which file and why.

## Collect diagnostics from the command line

```sh
osmates diagnostics
osmates diagnostics dev --last 6h
osmates diagnostics dev --output ~/Desktop --audit
osmates diagnostics --list
```

It makes the same archive as the app. It writes `OSMates-Diagnostics-<date>.zip` into the current folder, or into the file or folder `--output` names, and never over a file that's there. `--last` takes 1h to 7d. `--leave-out logs`, `reports`, `panics`, `machines` or `guest` leaves a part out, `--audit` adds agent activity, and `--keep-personal-details` keeps names. `--list` shows what each part would hold and writes nothing. `--json` prints the result as JSON. Control-C cancels and writes nothing. A machine name that isn't in the library leaves the guest logs out, and the manifest says why.

An AI agent with a shell can run it for you. No MCP tool collects diagnostics.

## What goes in

- OSMates' logs: what OSMates, `osmatesd`, `osmates` and the machines' workers logged, the updater's lines, Virtualization's errors, and the kernel's lines about OSMates.
- Crash and resource reports of OSMates' processes, and of Virtualization's services that ran for them.
- Panic and memory reports of your Mac, cut down to OSMates' processes.
- Machines: each machine's settings, the end of its console, and the events `osmatesd` keeps.
- Guest logs, for the chosen machine while it runs: the guest agent's log, or on Windows the System log's bugchecks, shutdowns, storage errors and service failures.
- Agent activity, off by default: what agents, the app and the command line did, from the [audit trail](agents.md#see-what-agents-did).
- Always: a manifest that says what each file holds and what was left out, OSMates' and your Mac's versions, and `osmatesd`'s jobs by their kind and state.

## What never goes in

No image of any kind: no screenshot, thumbnail or snapshot screen. No disk, memory, TPM state or NVRAM. No clipboard, typed text, or what's in workspaces and shares. No job's command line, and no SSH key, token or password.

## Personal details

Hide personal details replaces your home folder with `~`, your account's and your Mac's names, the names of machines and their guests, guest accounts, shared folders, the folders under your home, public IP addresses and hardware addresses. Secrets such as tokens and passwords go whether it's on or off.

It can't hide what OSMates doesn't know: a name a guest wrote in its own log, or machine names while `osmatesd` doesn't answer, which the sheet says before you save. A name of one or two letters stays outside paths. Look through the archive before you send it: it's text.

## On a standard account

macOS lets only administrators read its unified log and the system's reports. On a standard account the archive has `osmatesd`'s own log instead, with Machines on the running machines' logs too, and no panic or memory report.

## Send crash reports and usage statistics

Settings > Privacy has two switches, both off until you turn one on. The welcome has them too.

- Send crash reports: when an OSMates program crashes or the app stops responding. A report says which program, where in the OSMates or macOS code it stopped, and for a crash the kind of crash and how long the program had run, for a hang how long it stopped responding.
- Send usage statistics: once a day, for the day before. How much memory your Mac has, how many Linux, macOS and Windows machines you have and, for each Linux machine, whether it came from Debian, Ubuntu, Fedora or another image, then that day's starts, failed starts and OSMates crashes.

Every report also has the OSMates and macOS versions, the model of your Mac, the day, whether it came from a release or a beta build, and a random ID of its own.

Only what happens after you turn a switch on is reported. Turning a switch off deletes what wasn't sent.

Reports never hold machine names, file or folder names, user or account names, the name of your Mac, IP addresses, anything from inside your machines, or an identifier for you or your Mac. Reports from one Mac look alike and can be grouped.

Show Reports…, beside Last sent, lists what waits and what was sent, and shows each report exactly as it goes. Find (⌘F) searches the report, and Done or Escape closes it. When OSMates can't read the reports, it says so, with Try Again. Reports go to osmates.com once a day, and once when a switch goes on. When it can't take them, they wait on your Mac and the pane says why.

Only OSMates downloaded from osmates.com sends reports. A build you made yourself says "This build doesn't send reports."

An organization can turn both off for its Macs: a configuration profile that sets `AllowsReports` to false in the `com.osmates.OSMates` domain. Then the switches are off and can't be changed, and they stay off when the profile is removed.

Diagnostics stay separate: an archive is made only when you ask, saved where you choose, and never sent.

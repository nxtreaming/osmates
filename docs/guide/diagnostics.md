# Report a problem

Report beta problems in the `#osmates-feedback` forum on Discord. Collect a diagnostics archive when you need logs and version details to help explain what happened.

## Collect diagnostics in the app

1. Choose Help > Collect Diagnostics…. The library opens a sheet.
2. Choose the affected Machine, or None. The selected machine is the default.
3. Choose the time range under Logs from. It starts at 24 hours; you can choose one hour to seven days.
4. Review the switches under What Goes In. Each describes its contents or explains why it can't be read.
5. Leave Hide personal details on unless you need the original names. Check Never in the Archive for the exclusions.
6. Click Save… and choose a location.

Collection can take a few minutes. The sheet shows progress; Cancel stops it and writes nothing.

When finished, the sheet shows the file name, size and anything left out. Click Show in Finder to find it, then Done to close the sheet. If saving fails, OSMates names the file and explains why.

The archive is a zip of text files, at most 20 MiB. OSMates saves it only when asked and never sends it automatically.

## Review and send the archive

1. Open the archive and read the text before sharing it.
2. Post your problem in `#osmates-feedback`.
3. Keep the archive on your Mac until you're asked for it in the post. Follow the instructions there to send it privately.

Every tester can read that forum. Don't attach the archive to a forum post.

Hide personal details replaces your home folder with `~` and removes known identifying names and addresses. These include your account and Mac names, machine and guest names, guest accounts, shared folders, folders under your home, public IP addresses and hardware addresses.

Tokens and passwords are removed whether this switch is on or off. Redaction can't catch names OSMates doesn't know, such as a name written by a guest into its log. Machine names may remain if `osmatesd` isn't answering; the sheet warns you before saving. Names of one or two letters remain outside paths.

## Collect diagnostics from the command line

```sh
osmates diagnostics
osmates diagnostics dev --last 6h
osmates diagnostics dev --output ~/Desktop --audit
osmates diagnostics --list
```

This creates the same archive as the app: `OSMates-Diagnostics-<date>.zip` in the current folder, unless you choose an output. It never overwrites an existing file. Control-C cancels without writing an archive.

| Option | What it does |
|---|---|
| `--output <path>` | Chooses an output file or folder. |
| `--last <duration>` | Selects one hour to seven days of logs, such as `6h` or `2d`. Default: `24h`. |
| `--leave-out <part>` | Omits `logs`, `reports`, `panics`, `machines` or `guest`. |
| `--audit` | Adds agent activity. |
| `--keep-personal-details` | Keeps names and addresses that would otherwise be hidden. |
| `--list` | Previews the contents without writing an archive. |
| `--json` | Prints the result as JSON. |

If the machine name isn't in the library, guest logs are omitted and the manifest explains why. An AI agent with a shell can run the command; there is no diagnostics MCP tool. See the [command reference](../reference/cli.json).

## Check what the archive contains

| Part | Contents |
|---|---|
| OSMates logs | Logs from the app, `osmatesd`, `osmates` and machine workers; updater messages, Virtualization errors and kernel messages about OSMates. |
| Crash and resource reports | Reports for OSMates processes and the Virtualization services used by them. |
| Panic and memory reports | Mac reports reduced to OSMates processes. |
| Machines | Machine settings, the end of each console log and events kept by `osmatesd`. |
| Guest logs | Logs from the selected running machine: its guest agent log, or Windows System log bugchecks, shutdowns, storage errors and service failures. |
| Agent activity | Actions by agents, the app and the command line from the [audit trail](agents.md#see-what-agents-did). Off by default. |
| Always included | A manifest describing files and omissions, OSMates and Mac versions, and `osmatesd` jobs by kind and state. |

Images never go in, including screenshots, thumbnails and snapshot screens. Neither do disks, memory contents, TPM state or NVRAM.

Clipboard contents, typed text, workspace and shared-folder contents are excluded. So are job command lines, SSH keys, tokens and passwords.

On a standard Mac account, system logs and reports aren't available. The archive uses `osmatesd`'s own log instead. With Machines selected, it also includes running machines' logs. Panic and memory reports are omitted because macOS requires an administrator to read them.

## Send crash reports and usage statistics

1. Choose OSMates > Settings… and open Privacy.
2. Turn on Send crash reports, Send usage statistics or both.
3. Use Show Reports… beside Last sent to inspect reports waiting to go or already sent.

Both switches start off and also appear during welcome. Only events after you turn a switch on are reported. Turning it off deletes unsent reports.

Crash reports cover an OSMates program crashing or the app becoming unresponsive. They identify the program and where it stopped in OSMates or macOS code. A crash report includes the crash type and how long the program ran; a hang report includes how long it stopped responding.

Usage statistics cover the previous day:

- Your Mac's memory and counts of Linux, macOS and Windows machines.
- Whether each Linux machine came from Debian, Ubuntu, Fedora or another image.
- Counts of starts, failed starts and OSMates crashes.

Every report also includes OSMates and macOS versions, your Mac model, the day, release or beta build status and a random report ID.

Reports exclude machine, file, folder, account and Mac names, IP addresses and content from inside machines. They contain no identifier for you or your Mac, though reports from the same Mac can look alike and be grouped.

### Inspect reports or stop sending them

Show Reports… displays each report exactly as sent. Use Find (⌘F) to search it, then Done or Escape to close. If reports can't be read, click Try Again.

Reports go to osmates.com once a day and when you turn on a switch. If the service can't accept them, they wait on your Mac and Privacy explains why.

Only OSMates downloaded from osmates.com sends reports. A build from source says “This build doesn't send reports.”

To stop sending reports, turn the switches off. An organization can also set `AllowsReports` to false in the `com.osmates.OSMates` configuration-profile domain. This locks both switches off. They remain off after the profile is removed.

These reports are separate from the diagnostics archives you collect and send yourself.

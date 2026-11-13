# Report a problem

Report problems in the `#osmates-feedback` forum on Discord. Add a diagnostics archive when logs and version details would help.

## Collect diagnostics in the app

1. Choose **Help > Collect Diagnostics…**.
2. Choose the **Machine** with the problem, or **None**.
3. Choose the time range under **Logs from**. The default is 24 hours.
4. Review the switches under **What Goes In**.
5. Leave **Hide personal details** on unless you need the original names.
6. Click **Save…** and choose a location.

Collection can take a few minutes. When it finishes, click **Show in Finder**.

The archive is a zip of text files, 20 MiB at most. It's saved only when you ask and never sent automatically.

## Collect diagnostics from the command line

```sh
osmates diagnostics
osmates diagnostics dev --last 6h
osmates diagnostics --list
```

The archive is the same as the app's. It's saved as `OSMates-Diagnostics-<date>.zip` in the current folder. Existing files are never overwritten. Add `--list` to preview the contents without saving. See the [command reference](https://osmates.com/docs/cli/diagnostics) for the other options.

## Review and send the archive

1. Open the archive and read it.
2. Post your problem in `#osmates-feedback`.
3. Keep the archive until you're asked for it. Send it privately, as the post explains.

Every tester can read the forum. Don't attach the archive to a post.

**Hide personal details** replaces your home folder with `~` and removes known names and addresses. Tokens and passwords are always removed. Names it doesn't know, such as one a guest writes in its own log, can remain.

### What the archive contains

| Part | Contents |
|---|---|
| Logs | OSMates logs, updater messages and Virtualization errors |
| Crash and resource reports | Reports for OSMates processes |
| Panic and memory reports | Mac reports, cut down to OSMates |
| Machines | Machine settings and the end of each console log |
| Guest logs | Logs from the selected running machine |
| Agent activity | The [audit trail](agent-history.md#see-what-agents-did). Off by default |

It never contains screenshots, disks, memory contents, clipboard text, typed text, shared folders, SSH keys, tokens or passwords.

On a standard Mac account, panic and memory reports are left out because macOS requires an administrator to read them.

## Send crash reports and usage statistics

Both are off by default.

1. Choose **OSMates > Settings…** and open **Privacy**.
2. Turn on **Send crash reports**, **Send usage statistics** or both.
3. Click **Show Reports…** to read what's waiting or already sent.

Only events after you turn a switch on are reported. Turning a switch off deletes unsent reports.

A crash report names the OSMates program that crashed and where it stopped. A usage report covers the previous day:

- Your Mac's memory and the number of Linux, macOS, Windows and FreeBSD machines.
- Whether each Linux machine came from Debian, Ubuntu, Fedora or another image.
- Counts of starts, failed starts and crashes.

Every report adds the OSMates and macOS versions, your Mac model and a random report ID. Reports contain no machine, file, account or Mac names, no IP addresses and nothing from inside a machine.

Only OSMates downloaded from osmates.com sends reports. Reports go to osmates.com once a day.

An organization can lock both switches off by setting `AllowsReports` to false in the `com.osmates.OSMates` configuration-profile domain.

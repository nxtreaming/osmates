# Install OSMates

Download the disk image, drag OSMates to Applications and open it. Then add the `osmates` command to your shell, if you want it.

## Download it

Each release is a notarized disk image, `OSMates-<version>.dmg`, on downloads.osmates.com. During the private beta, builds go to people with an email invite.

## Open it the first time

1. Open the disk image and drag OSMates to Applications.
2. Open OSMates from Applications. macOS asks once whether to open an app downloaded from the internet.

OSMates needs macOS 27 or later. On an earlier macOS, macOS won't open it and says which version it needs.

The first time it opens, OSMates registers `osmatesd`, the background service that runs your machines, and welcomes you:

- Your machines run in the background service, which keeps them running after you quit OSMates. Settings > General turns it off.
- Create Debian Machine makes a Debian 13 machine without a desktop, reached from Terminal or by agents, and starts it once it's ready. Choose Another System… opens New Machine… instead. Nothing is downloaded before you choose.
- Connect an Agent opens the [agents guide](agents.md).
- OSMates has no telemetry and sends no crash reports. It goes online for updates and for the systems you install. The welcome links the privacy policy and the terms of service.

Not Now closes the welcome. Help > Welcome to OSMates opens it again.

Opened straight from the disk image, OSMates won't register its service. It asks you to move it to Applications first, and welcomes you again from there.

If macOS wants you to allow OSMates in Login Items, the welcome and the library say so. Choose Open Login Items Settings and turn OSMates on there. OSMates sees the change when you come back to it.

Settings > General shows the background service and its version, with Register or Unregister, or Open Login Items Settings while it waits for approval. Once you unregister it, OSMates leaves it off until you choose Register.

## Add the command line

The `osmates` command lives inside the app. Add this alias to your shell's startup file:

```sh
alias osmates=/Applications/OSMates.app/Contents/Helpers/osmates
```

Then check that it reaches the background service:

```sh
osmates status
```

[The command line](cli.md) has the rest.

## Update OSMates

OSMates updates itself with Sparkle while the app is open. Choose OSMates > Check for Updates…, or open Settings > Updates for:

- automatic checks and automatic downloads;
- Include beta versions, for the beta channel.

OSMates never asks whether to check: the welcome turns automatic checks on, with a switch to turn them off. Only official builds check. A build you make from source never does.

A configuration profile can skip the welcome with the key `WelcomeShown` set to true in the preference domain `com.osmates.OSMates`. Set `SUEnableAutomaticChecks` to true in the same profile to keep automatic checks on.

### When machines run

An update replaces OSMates while machines and jobs may still run in the earlier version. The new version finishes the update when you open it:

- If nothing runs, it finishes by itself.
- Otherwise it asks once what happens to each machine and job: Suspend, Shut Down or Wait for a machine, and Wait or Cancel for a job. Suspend is the default where the machine can be suspended and your Mac has room for its memory.
- The machines you suspend or shut down start again once the update is finished, with their windows as they were. Their guest agents update by themselves.
- Each machine's first start on the new version saves its disk as a snapshot first, so you can [go back](snapshots.md#after-an-osmates-update).

Until then, the command line can't reach the machines: a command that reaches the earlier osmatesd exits 75 and says what the update waits for. Agents' MCP sessions go on across the update.

A Windows machine can be suspended across an update only when the update leaves OSMates' own engine as it was. A machine whose memory the update saved but the new version can't load starts from its disk instead, and its status says why.

On a Mac nobody sits at, finish the update from the logged-in user's session:

```sh
/Applications/OSMates.app/Contents/MacOS/OSMates --finish-update
```

It uses the default for each machine and job. To choose, add `--choose <id>=<choice>` for each, with `suspend`, `shutDown`, `wait` or `cancel`; `osmates status` lists the ids and what each offers. It exits 0 once every machine is back, also when the new version already runs and still brings machines back, 1 with the reason and the machines that didn't come back, or 64 for a choice a machine or job doesn't offer.

Over ssh, the app has to run in the user's session, so start it with `open`, then check the result:

```sh
open -n -W -a OSMates --args --finish-update
osmates status
```

`open` doesn't pass on the app's exit status, so `osmates status` shows whether the update finished.

## Uninstall OSMates

1. Delete the machines you don't want to keep, with Delete… in the library or `osmates vm delete`. Shut down the rest.
2. Take back what OSMates added for your tools, if you used them: `osmates mcp uninstall <client>` for each agent, and `osmates ssh-config uninstall`.
3. In Settings > General, choose Unregister.
4. Quit OSMates and move it to the Trash.

Machines you kept, agents' permissions, SSH keys and the audit trail stay in `~/Library/Application Support/OSMates`. Downloaded images stay in `~/Library/Caches/OSMates`. Delete both folders to remove them too. The audit trail's files are locked: run `chflags -R nouchg,nouappnd ~/Library/Application\ Support/OSMates/Audit` first.

# Install OSMates

Download the disk image, drag OSMates to Applications and register its background service. Then add the `osmates` command to your shell, if you want it.

## Download it

Each release is a notarized disk image, `OSMates-<version>.dmg`, on downloads.osmates.com. During the private beta, builds go to people with an email invite.

## Open it the first time

1. Open the disk image and drag OSMates to Applications.
2. Open OSMates from Applications. macOS asks once whether to open an app downloaded from the internet.
3. In the library, choose Register. That starts `osmatesd`, the background service that runs your machines.

Opened straight from the disk image, OSMates won't register its service. It asks you to move it to Applications first.

If macOS wants you to allow OSMates in Login Items, the library says so. Choose Open Login Items Settings and turn OSMates on there.

Settings > General shows the background service and its version, with Register or Unregister.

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

At its second launch, OSMates asks whether to check for updates by itself. Only official builds check. A build you make from source never does.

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

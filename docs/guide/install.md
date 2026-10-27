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

## Uninstall OSMates

1. Delete the machines you don't want to keep, with Delete… in the library or `osmates vm delete`. Shut down the rest.
2. Take back what OSMates added for your tools, if you used them: `osmates mcp uninstall <client>` for each agent, and `osmates ssh-config uninstall`.
3. In Settings > General, choose Unregister.
4. Quit OSMates and move it to the Trash.

Machines you kept, agents' permissions and SSH keys stay in `~/Library/Application Support/OSMates`. Downloaded images stay in `~/Library/Caches/OSMates`. Delete both folders to remove them too.

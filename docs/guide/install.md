# Install OSMates

Download the disk image, drag OSMates to Applications and open it. Then add the `osmates` command to your shell, if you want it.

## Download it

Each release is a notarized disk image, `OSMates-<version>.dmg`. During the private beta, testers download it from [osmates.com/beta](https://osmates.com/beta) after signing in with Discord. A tester has the OSMates Beta role in our Discord server and has accepted the server's rules. Invites go out by email.

## Open it the first time

1. Open the disk image and drag OSMates to Applications.
2. Open OSMates from Applications. macOS asks once whether to open an app downloaded from the internet.

OSMates needs macOS 27 or later. On an earlier macOS, macOS won't open it and says which version it needs.

The first time it opens, OSMates registers `osmatesd`, the background service that runs your machines, and welcomes you:

- Your machines run in the background service, which keeps them running after you quit OSMates. The welcome shows it only when it needs you, with what to do. Settings > General turns it off.
- Create Debian Machine makes a Debian 13 machine without a desktop, reached from Terminal or by agents, and starts it once it's ready. Choose Another System… opens New Machine… instead. Nothing is downloaded before you choose.
- Connect an Agent… opens Settings > Agents, where you connect your agent apps ([AI agents](agents.md)).
- On a beta, Beta Updates connects this Mac to your tester account, the same as in Settings > Updates (see [Beta updates](#beta-updates)).
- OSMates goes online for updates and for the systems you install. It sends crash reports and usage statistics only if you turn them on, with the welcome's two switches or in Settings > Privacy; both start off. A beta asks testers to turn on Send crash reports. The welcome links the privacy policy and the terms of service.

Not Now closes the welcome. Help > Welcome to OSMates opens it again.

Opened straight from the disk image, OSMates won't register its service. It asks you to move it to Applications first, and welcomes you again from there.

If macOS wants you to allow OSMates in Login Items, the welcome and the library say so. Choose Open Login Items Settings and turn OSMates on there. OSMates sees the change when you come back to it.

Settings > General shows the background service's Status and Version, with Details for its process and running networks, and Register or Unregister…, or Open Login Items Settings while it waits for approval. Unregister… asks first. Once you unregister it, OSMates leaves it off until you choose Register.

## Add the command line

The `osmates` command lives inside the app. To run it by name in Terminal, open OSMates > Settings… and choose Command Line. It has two switches:

- **osmates in Terminal** links `~/.local/bin/osmates` to this copy of OSMates. It needs no administrator password, and updates keep the link working.
- **Add ~/.local/bin to the PATH** adds two lines to the end of your login shell's startup file, after copying an existing file to a backup beside it, or makes the file: `~/.zprofile` for zsh, the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` for bash, or a file of its own, `~/.config/fish/conf.d/osmates.fish`, for fish. Skip it if your shell already looks in `~/.local/bin`.

Each switch removes exactly what it added. Turning off the link leaves the PATH lines, since other tools in `~/.local/bin` may use them. If OSMates can't change the file, Settings shows the lines to add yourself, each with Copy. With another shell, with `ZDOTDIR` set for zsh, with `XDG_CONFIG_HOME` set for fish, or with a Terminal profile that runs a command or a shell that is not a login shell, which skips these files, add `~/.local/bin` to the PATH yourself.

Open a new Terminal window, then check that it reaches the background service:

```sh
osmates status
```

To put `osmates` on the PATH of every account on this Mac instead, run this once as an administrator. While there is no `~/.local/bin/osmates`, Settings then shows the link you made instead of the switches:

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/OSMates.app/Contents/Helpers/osmates /usr/local/bin/osmates
```

If you move OSMates, Terminal says `command not found: osmates` until you open OSMates once. It points its link at the new place then.

[The command line](cli.md) has the rest.

## Update OSMates

OSMates updates itself with Sparkle while the app is open. Choose OSMates > Check for Updates…, or open Settings > Updates for:

- automatic checks and automatic downloads;
- Include beta versions, for the beta channel.

OSMates never asks whether to check: the welcome turns automatic checks on, with a switch to turn them off. Only official builds check. A build you make from source never does.

A configuration profile can skip the welcome with the key `WelcomeShown` set to true in the preference domain `com.osmates.OSMates`. Set `SUEnableAutomaticChecks` to true in the same profile to keep automatic checks on.

### Beta updates

During the private beta, a beta gets its updates from osmates.com, which answers only a Mac connected to a tester's Discord account:

1. In Settings > Updates, or in the welcome, choose Connect….
2. Your browser opens osmates.com. Sign in with Discord if it asks.
3. Settings > Updates says "Connected as" your Discord name under Beta Updates, with Disconnect….

Until you connect, OSMates can't check for updates, and Check for Updates… shows an error.

A beta gets the betas that come after it, so it has no Include beta versions switch. If your access changes, Settings > Updates says so: accept the Discord server's rules, your beta access ended, or it can't check right now. Disconnect… asks first, then forgets this Mac on osmates.com and on your Mac. If osmates.com no longer knows this Mac, Connect… shows again.

Report problems in the `#osmates-feedback` forum on Discord. Each release's notes are posted in `#osmates-releases`.

### When machines run

An update replaces OSMates while machines and jobs may still run in the earlier version. The new version finishes the update when you open it:

- If nothing runs, it finishes by itself.
- Otherwise it asks once, in Finish Updating OSMates: a table of each machine and job with its Name, its State and What Happens to it, Suspend, Shut Down or Wait for a machine, and Wait or Cancel for a job. Suspend is the default where the machine can be suspended and your Mac has room for its memory. Finish Update does it. Later leaves it for now: the library then shows the same table, read only, with Finish Update…, and the [menu bar](app.md#use-the-menu-bar) has Finish Updating OSMates….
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

1. Delete the machines you don't want to keep, with Delete Machine… in the library or `osmates vm delete`. Shut down the rest.
2. Take back what OSMates added for your tools, if you used them: `osmates mcp uninstall <client>` for each agent, and `osmates ssh-config uninstall`.
3. In Settings > Command Line, turn off both switches. Then in Settings > General, choose Unregister…. Remove a link you made with `sudo` yourself: `sudo rm /usr/local/bin/osmates`.
4. Quit OSMates and move it to the Trash.

Machines you kept, agents' permissions, SSH keys, the audit trail and recordings stay in `~/Library/Application Support/OSMates`. Downloaded images stay in `~/Library/Caches/OSMates`. Delete both folders to remove them too. The audit trail's files are locked: run `chflags -R nouchg,nouappnd ~/Library/Application\ Support/OSMates/Audit` first.

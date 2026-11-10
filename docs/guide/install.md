# Install and update OSMates

Install the private beta and connect your account for updates. You can also add the `osmates` command to Terminal or remove OSMates when you're done.

## Download it

1. Follow the invite sent by email.
2. Sign in with Discord at [osmates.com/beta](https://osmates.com/beta). You need the OSMates Beta role and must accept the Discord server's rules.
3. Download `OSMates-<version>.dmg`, the notarized disk image for that release.

Check the [Mac requirements](requirements.md#check-your-mac) before downloading. An earlier macOS won't open OSMates and tells you which version it needs.

## Open it the first time

1. Open the disk image and drag OSMates to Applications.
2. Open OSMates from Applications. Confirm when macOS asks about an app downloaded from the internet.
3. In Welcome to OSMates, review First Machine for its name, system, resources and download size.
4. Under Beta Updates, choose Connect… and [connect your tester account](#connect-for-beta-updates).
5. Choose Create Debian Machine to use the proposed machine. Choose Another System… opens [New Machine](app.md#create-a-machine) instead.

OSMates registers its background service, `osmatesd`, on first launch. It runs under your account and keeps machines running after you quit the app. Each machine runs in its own process and survives a restart of the service.

Create Debian Machine uses the [Debian defaults](requirements.md#see-what-each-machine-gets), your account name and public keys in `~/.ssh`. It makes a machine without a desktop for Terminal or an agent. Nothing downloads until you choose a system.

Until you have a machine, Create Debian Machine is the default button. It closes the welcome and shows download progress in the library sidebar. The machine starts when ready, while OSMates is open.

If there's too little disk space, the welcome tells you how much to free. Creation is unavailable if the background service isn't running or your Mac can't run virtual machines.

Connect an Agent… opens Settings > Agents. Follow [Let your agent drive](agents.md) to connect an agent app.

Crash reports and usage statistics start off. Turn them on separately in the welcome or Settings > Privacy. The beta asks testers to turn on Send crash reports. The welcome also links the privacy policy and terms of service. OSMates goes online to check for updates and download systems.

Choose Not Now, or Done once you have machines, to close the welcome. New Machine… and Help > Collect Diagnostics… also close it. Reopen it with Help > Welcome to OSMates.

### Start the background service

If you opened OSMates from the disk image, move it to Applications first. It won't register the service from the disk image and shows the welcome again from Applications.

Background Service appears in the welcome only when it needs your attention. If the welcome or library asks you to allow the service:

1. Choose Open Login Items Settings.
2. Turn on OSMates in Login Items.
3. Return to OSMates. It checks the setting again.

Settings > General shows the service's Status and Version. Details shows its process and running networks. Choose Unregister… to turn it off, after confirmation. OSMates leaves it off until you choose Register. While macOS needs your permission, this pane offers Open Login Items Settings.

## Add the command line

1. Choose OSMates > Settings… > Command Line.
2. Turn on **osmates in Terminal**. This links `~/.local/bin/osmates` to the command inside the app, without an administrator password.
3. Turn on **Add ~/.local/bin to the PATH** unless your shell already searches that folder.
4. Open a new Terminal window and check the connection:

```sh
osmates status
```

The link keeps working after updates. If you move the app and Terminal says `command not found: osmates`, open OSMates once to update the link.

### Set up your shell

The PATH switch adds two lines to your login shell's startup file. It backs up an existing file beside it before editing, or creates the file if needed.

| Shell | File |
|---|---|
| zsh | `~/.zprofile` |
| bash | The first existing file of `~/.bash_profile`, `~/.bash_login` and `~/.profile`; creates `~/.bash_profile` if none exists |
| fish | `~/.config/fish/conf.d/osmates.fish` |

Each switch removes only what it added. Turning off the command link leaves the PATH lines because other tools may use them.

If OSMates can't edit the file, Settings shows the lines to add, with Copy. Add `~/.local/bin` to PATH yourself when you use:

- another shell;
- `ZDOTDIR` for zsh or `XDG_CONFIG_HOME` for fish;
- a Terminal profile that runs a command or a shell that skips login startup files.

To install the command for every account on this Mac, run:

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/OSMates.app/Contents/Helpers/osmates /usr/local/bin/osmates
```

This needs an administrator password. While `~/.local/bin/osmates` is absent, Settings shows this link instead of the switches.

See [The command line](cli.md) for commands to try next.

## Connect for beta updates

1. In Settings > Updates, or Beta Updates in the welcome, choose Connect….
2. Sign in with Discord on osmates.com when the browser opens.
3. Return to Settings > Updates. Beta Updates says Connected as, followed by your Discord name.

Until you connect, Check for Updates… shows an error. A beta receives later beta releases, so it has no Include beta versions switch.

If your access changes, Settings explains whether you need to accept the server's rules, your beta access ended or the check failed. Disconnect… asks first, then removes this Mac from your account and forgets the connection locally. If osmates.com no longer recognizes this Mac, Connect… appears again.

Report problems in the `#osmates-feedback` forum on Discord. Release notes appear in `#osmates-releases`.

## Update OSMates

Choose OSMates > Check for Updates…, or open Settings > Updates to change automatic checks and downloads. On a release outside the beta channel, Include beta versions lets you receive betas.

OSMates uses Sparkle to update while the app is open. The welcome turns automatic checks on and has a switch to turn them off. Only official builds check for updates. Builds made from source don't.

For a managed installation, set `WelcomeShown` to true in a configuration profile for `com.osmates.OSMates` to skip the welcome. Set `SUEnableAutomaticChecks` to true there to keep automatic checks on.

### Finish an update with machines running

Open the new version to finish the update. If no machines or jobs are running, it finishes by itself. Otherwise:

1. Review Finish Updating OSMates. It lists each machine and job by Name, State and What Happens.
2. Choose Suspend, Shut Down or Wait for each machine, and Wait or Cancel for each job. Suspend is the default when supported and there's room for memory.
3. Click Finish Update.

Choose Later to leave the update pending. The library keeps the same list, read only, with Finish Update…. The [menu bar](app.md#use-the-menu-bar) offers Finish Updating OSMates… too.

Machines you suspend or shut down start again after the update, with their windows restored. Guest agents update automatically. Each machine's first start saves a snapshot of its disk so you can [go back](snapshots.md#recover-after-an-osmates-update).

Until the update finishes, commands that reach the earlier `osmatesd` exit with code 75 and explain what's still running. MCP calls report errors too. Agents' MCP sessions continue across the update.

A Windows machine can stay suspended across an update only if the engine hasn't changed. If the new version can't load saved memory, the machine starts from disk and its status explains why.

### Finish an update from Terminal

On an unattended Mac, run this in the logged-in user's session:

```sh
/Applications/OSMates.app/Contents/MacOS/OSMates --finish-update
```

It needs [OSMates Pro](editions.md#what-pro-adds). Finish Update in the app doesn't.

It uses the default choice for each machine and job. To choose, add `--choose <id>=<choice>` for each one. Use `suspend`, `shutDown`, `wait` or `cancel`. `osmates status` lists the IDs and available choices.

| Exit code | Meaning |
|---|---|
| `0` | Every machine is back, including when the new version was already restoring them |
| `1` | The update failed; output explains why and lists machines that didn't return |
| `64` | A machine or job doesn't offer the choice you gave |

Over SSH, use `open` to launch the app in the user's session:

```sh
open -n -W -a OSMates --args --finish-update
osmates status
```

`open` doesn't return the app's exit code. Check `osmates status` to confirm the update finished.

## Uninstall OSMates

1. Delete unwanted machines with Delete Machine… in the library or `osmates vm delete`. Shut down the machines you want to keep.
2. Remove agent connections with `osmates mcp uninstall <client>` for each client. Run `osmates ssh-config uninstall` if you set up SSH by name.
3. Turn off both switches in Settings > Command Line. Remove a link installed with `sudo` yourself: `sudo rm /usr/local/bin/osmates`.
4. In Settings > General, choose Unregister….
5. Quit OSMates and move it to the Trash.

Your machines, agent permissions, SSH keys, audit trail and recordings remain in `~/Library/Application Support/OSMates`. Downloaded images remain in `~/Library/Caches/OSMates`.

To remove that data too, delete both folders. The audit files are locked, so unlock them first:

```sh
chflags -R nouchg,nouappnd ~/Library/Application\ Support/OSMates/Audit
```

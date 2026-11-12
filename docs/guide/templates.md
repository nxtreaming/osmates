# Make machines from a template

Set a machine up once, make it a template, then make machines from it. A template never changes, and each new machine starts as the template is.

## Make a template

1. Set the machine up the way new machines should start.
2. Shut it down.
3. Select it in the library and choose **Machine > Make Template**.

In Terminal:

```sh
osmates template make base
```

The machine moves to **Templates** in the sidebar. A template doesn't start, and its settings, snapshots and disk can't change.

Only a shut-down machine can become a template, not a suspended or temporary one. **Start at Login** is turned off.

Making a template needs OSMates Pro. Making machines from one works in every edition.

## Make a machine from a template

1. Select the template and choose **New Machine from Template…**.
2. Enter a name and click **Create**.

In Terminal:

```sh
osmates vm clone base web
osmates vm start web
```

The new machine is a clone. It takes no space until it writes, and its writes never reach the template. It has its own name, MAC address and identity, and no forwarded ports. Add `--snapshot` to start from one of the template's snapshots.

The first start takes a moment longer. A Windows disk can take about 20 seconds.

A Windows machine needs its own license: [Activate Windows](windows.md#activate-windows). A macOS machine may ask you to sign in to your Apple Account again. For Xcode, it can [keep the template's identifier](clone.md#keep-a-macos-machines-identifier).

Agents see your templates in `vm_list` and clone them with `vm_clone`. Only you can make a template.

## See your templates

```sh
osmates template list
```

Each line shows a template, its system and the machines made from it. Machines made before the template last changed are listed apart. `vm list` marks templates with `(template)`.

To use a template on another Mac, [push it to a registry](registries.md).

## Change a template

1. Select the template and choose **Turn Back into Machine**.
2. Start it, make your changes and shut it down.
3. Make it a template again.

Machines made earlier keep their disks. New machines use the changed template.

In Terminal, `osmates template remove base` turns a template back into a machine.

## Delete a template

Delete it like any machine, with **Delete Machine…** or `osmates vm delete base`. Machines made from it keep working. The space comes back after the template and all its machines are gone.

## The template for agents

Commands that name no machine use one Linux template. It's Debian 13 without a desktop, with the guest agent, 2 CPUs, 1 GiB of memory and an 8 GiB disk.

```sh
osmates run -- make test
osmates vm clone scratch --preset agent-sandbox
osmates code .
```

The first command that needs it makes the template, named `agent-linux`. That adds a minute or two. To make it ahead of time:

```sh
osmates vm create agent-linux --image agent-linux
```

Agents use it too: `vm_run` and `vm_clone` without `source` clone it. Until it exists, those calls fail and say why.

To start over, delete the template. The next command makes a new one.

To change it:

1. Turn it back into a machine and start it.
2. Make your changes.
3. Empty its machine ID, so each new machine makes its own:

   ```sh
   osmates vm exec agent-linux -- truncate -s 0 /etc/machine-id
   ```

4. Shut it down and make it a template again. This step needs OSMates Pro.

While `agent-linux` is a machine, commands that name no machine make another template. A template you make from another machine doesn't replace it.

## Make a template for Xcode work

`macos-xcode` is macOS with your Mac's Xcode and the iOS Simulator. Its account signs in by itself, so tests run with nobody at the machine.

Before you start:

- Install Xcode in `/Applications` and open it once.
- You need OSMates Pro, as for any template.
- Leave about 90 GB free. The creation downloads macOS and about 8 GB for the Simulator.

Run:

```sh
osmates vm create xcode --image macos-xcode --password-stdin --agree-to-xcode-license
```

Type the account's password and press Return. `--agree-to-xcode-license` says you agree to Xcode's license, which Xcode shows on your Mac.

Xcode's license lets you use this template only on Macs you own or control. Don't share it or a disk you export from it.

The creation installs macOS, copies Xcode in, downloads the Simulator and makes `xcode` a template. Nothing signs in to an Apple Account. Add `--xcode /Applications/Xcode-beta.app` to copy another Xcode.

## Run Xcode tests in a throwaway machine

Each run clones the template, copies your project in, runs the tests on the account's desktop and deletes the clone.

```sh
osmates run xcode --desktop -- xcrun simctl list devices available
osmates run xcode --desktop --copy-in ./MyApp:/Users/<you>/MyApp --copy-out /Users/<you>/MyApp.xcresult:./MyApp.xcresult -- xcodebuild test -project /Users/<you>/MyApp/MyApp.xcodeproj -scheme MyApp -destination 'platform=iOS Simulator,name=<simulator>' -resultBundlePath /Users/<you>/MyApp.xcresult
```

The first command lists the simulators. `osmates run` exits with the status of `xcodebuild`, and the result bundle comes back to `./MyApp.xcresult`, also when a test fails.

To use a newer Xcode, delete the template and make it again.

# Make machines from a template

Set a machine up once, make it a template, then make as many machines from it as you need. Each one starts as the template is, in seconds, and the template never changes.

## Make a template

1. Set the machine up the way new machines should start: update its system, install what you need and sign in once.
2. Shut it down.
3. Select it in the library and choose Machine > Make Template.

From Terminal:

```sh
osmates template make base
```

The machine moves to the sidebar's Templates section. From then on it doesn't start, and its settings, snapshots and disk don't change. OSMates refuses Start, Machine Settings, Take Snapshot, Revert, Compact Disk, a disk growth and a disc change for it.

Only a shut-down machine becomes a template. OSMates refuses a running or suspended machine, a temporary machine and a machine a program owns. A template doesn't start at login, so making one turns Start at Login off.

## Make a machine from a template

1. Select the template and choose New Machine from Template…. You can also choose New Machine… and pick the template at the top of the list.
2. Enter a name and click Create.

From Terminal:

```sh
osmates vm clone base web
osmates vm start web
```

The new machine is a clone, so it takes no space until it writes, and its writes never reach the template. It's a machine like any other: start it, change its settings and take snapshots. It takes the template's settings, its own name, identity and MAC address, and none of the template's forwarded ports. Add `--snapshot` to start it from one of the template's snapshots instead.

Its first start takes a moment longer: APFS gives the new disk its own data before the system boots. For a Windows disk in many pieces this can take up to about 20 seconds.

`osmates run base -- <command>` runs a command in a temporary machine made from the template, as it does from any machine.

A Windows machine made from a template is another PC and needs its own license. A macOS machine may ask for your Apple Account again for [iCloud](macos.md#use-icloud).

## See your templates

```sh
osmates template list
```

Each line names a template, its system and disk, and the machines made from it. A machine made before the template last changed is listed apart, since its disk holds the template as it was then. `vm list` marks templates with `(template)`, and `vm info` says when a machine became a template or which template a machine came from. The Info inspector shows Template Since and Made from Template.

## Change a template

1. Select the template and choose Turn Back into Machine, or run `osmates template remove base`.
2. Start the machine, make your changes and shut it down.
3. Make it a template again.

Machines made earlier keep their disks. New machines start from the changed template.

## Delete a template

Delete a template as you delete any machine, with Delete Machine… or `osmates vm delete base`. Machines made from it keep working: each holds its own copy of the blocks they share. The space comes back once the template and every machine made from it are gone.

## Templates and agents

Agents see your templates in `vm_list` and make machines from them with `vm_clone`, as they clone any machine. Only you make a template or turn one back into a machine.

## The template for agents

OSMates keeps one template ready for quick, throwaway work: Debian 13 without a desktop, with the guest agent installed, 2 CPUs, 1 GiB of memory and an 8 GiB disk. Commands that name no machine use it:

```sh
osmates run -- make test
osmates vm clone scratch --preset agent-sandbox
osmates code .
```

`osmates code` keeps its machine and gives it more memory and disk. See [Code with an agent in its own machine](code.md).

The first command that needs it makes it, which adds a minute or two, and more if Debian's image isn't downloaded yet. It shows in the Templates section as `agent-linux`. `osmates vm images` lists it as `agent-linux`, and `osmates vm create agent-linux --image agent-linux` makes it ahead of time.

Each machine made from it gets its own name, MAC address, SSH host keys and system machine ID, and the Mac's time.

Agents use it too: `vm_run` and `vm_clone` without `source` clone it. An agent can't make it, so until you have, those calls fail and say why.

To start over, delete the template. The next command that needs it makes a new one.

To change it, turn it back into a machine, start it and make your changes. Before you shut it down, empty its machine ID so that each new machine makes its own:

```sh
osmates vm exec agent-linux -- truncate -s 0 /etc/machine-id
```

Then shut it down and make it a template again. While it's a machine, commands that name no machine make another template.

A template you make from one of its machines, such as an `osmates code` machine, doesn't replace it. Commands that name no machine keep using the one OSMates made.

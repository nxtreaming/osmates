# vagrant-osmates

Run Vagrant machines in OSMates on an Apple silicon Mac. Each machine is a clone of a template in your library, or of the disk a box carries.

## Before you start

- Install OSMates and turn on **osmates in Terminal** in **OSMates > Settings… > Command Line**. See [Add the command line](https://osmates.com/docs/install#add-the-command-line).
- Install Vagrant 2.4 or later.
- Make a template to clone. For Linux:

```sh
osmates vm create debian-dev
osmates template make debian-dev
```

Set the machine up the way new machines should start before you make it a template. See [Make machines from a template](https://osmates.com/docs/templates).

## Install the plugin

```sh
cd integrations/vagrant
gem build vagrant-osmates.gemspec
vagrant plugin install ./vagrant-osmates-0.1.0.gem
```

## Make a machine from a template

1. Put this in a `Vagrantfile`:

```ruby
Vagrant.configure("2") do |config|
  config.vm.provider :osmates do |osmates|
    osmates.template = "debian-dev"
  end
end
```

2. Start it:

```sh
vagrant up --provider=osmates
vagrant ssh
```

To skip `--provider`, set `VAGRANT_DEFAULT_PROVIDER=osmates`.

The machine is named after the project folder and the Vagrant machine, such as `web-default-3f9a`. It appears in the library like any clone.

## Use a box

A box for OSMates holds a `metadata.json` with `"provider": "osmates"`. It names a template, or carries a disk.

### A box that names a template

```json
{
  "provider": "osmates",
  "architecture": "arm64",
  "template": "debian-dev"
}
```

Pack it and add it:

```sh
tar czf debian-dev.box -C example_box metadata.json
vagrant box add --name debian-dev debian-dev.box
```

Then set `config.vm.box = "debian-dev"` and leave out `osmates.template`. The template must exist on each Mac that uses the box.

### A box that carries a disk

`vagrant package` writes one from a machine:

```sh
vagrant package --output web.box
vagrant box add --name web web.box
```

The box holds the disk as qcow2, Vagrant's key for it, and this `metadata.json`:

```json
{
  "provider": "osmates",
  "architecture": "arm64",
  "disk": "disk.qcow2",
  "user": "me"
}
```

To make one by hand, export a shut-down machine with `osmates vm export <machine> disk.qcow2 --format qcow2` and write the `metadata.json` beside it. `user` is the guest account and can be left out.

The first `vagrant up` imports the disk as a template named `vagrant-<box>-<version>-<code>`. Later machines clone that template. A disk box suits Linux. For Windows and macOS, use a template box.

## Change the machine's settings

Set these in the provider block:

| Setting | What it does | Default |
|---|---|---|
| `template` | The template or machine to clone | The box's |
| `snapshot` | Clone this snapshot of the template | Its current state |
| `name` | The machine's name in OSMates | From the project and machine |
| `cpus` | Number of virtual CPUs | The template's |
| `memory` | Memory in megabytes, such as `4096`, or a size, such as `"8G"` | The template's |
| `gui` | Open the machine's window | `false` |
| `queue` | Wait for a free place instead of failing when OSMates runs its limit of machines | `false` |

`cpus` and `memory` apply at each `vagrant up` and `vagrant reload`.

## What each command does

| Command | In OSMates |
|---|---|
| `vagrant up` | Clones the template, sets forwards and shares, starts the machine and waits for its guest agent |
| `vagrant halt` | Shuts the guest down. `--force` turns it off |
| `vagrant reload` | Halts, applies the Vagrantfile and starts |
| `vagrant suspend`, `vagrant resume` | Saves the memory, then goes on where it was |
| `vagrant destroy` | Turns the machine off and deletes it. `--graceful` shuts the guest down first |
| `vagrant status` | The machine's state |
| `vagrant ssh` | Runs `osmates ssh` |
| `vagrant provision` | Runs the provisioners over ssh |
| `vagrant snapshot save`, `restore`, `list`, `delete`, `push`, `pop` | The machine's snapshots |
| `vagrant package` | Exports the disk into a box |
| `vagrant port` | The forwarded ports |

A snapshot holds the disk. Restoring one turns the machine off and boots it from the snapshot.

If `vagrant up` fails, the machine stays so you can look at it. `vagrant destroy` deletes it.

## Connect with ssh

`vagrant ssh` runs `osmates ssh`. It uses the machine's own key and the host key OSMates pinned. Arguments after `--` go to ssh, such as `vagrant ssh -- -L 8080:localhost:80`.

Provisioners and `vagrant ssh-config` use a key Vagrant keeps in `.vagrant`. At each `vagrant up` and `vagrant reload`, the guest agent adds it to the account's `authorized_keys`. Vagrant reaches the guest's port 22 through a forwarded port on `127.0.0.1`, from 2222 or the first free one from 2200.

### macOS and Windows guests

- macOS needs Remote Login. With macOS 27 or later in the guest and on the Mac, create the template with
  `osmates vm create --remote-login`; otherwise turn it on in the guest. Provisioners that use `sudo` need it without a password.
- Windows needs OpenSSH Server, as in [Add OpenSSH Server to Windows](https://osmates.com/docs/ssh#add-openssh-server-to-windows). Set `config.vm.communicator = "winssh"`. The key opens administrators' accounts only.

## Share folders

The project folder appears at `/vagrant` in the guest. Each synced folder is an OSMates share, linked from its guest path:

```ruby
config.vm.synced_folder "data", "/srv/data", osmates__read_only: true
```

- Linux and macOS guests only.
- A writable folder that holds a Git repository gets a warning. Programs in the guest can change its hooks, which run on your Mac.
- The guest path must be missing, an empty folder or a link.
- macOS can't make `/vagrant`, as its system volume is read-only. Use a path in the account's home.

## Limits

- Forwarded ports listen on `127.0.0.1` and `::1` only. Ports below 1024 are refused.
- Two macOS machines run at once, Apple's limit. Set `queue = true` to wait for one to stop.
- `vagrant box remove` leaves the template a disk box made. Delete it with `osmates vm delete <template>`.

## Run the tests

The tests need Ruby 2.6 or later and its bundled minitest and rake. They run against a fake `osmates` in `test/support`, with no Vagrant and no machine.

```sh
cd integrations/vagrant
rake test
```

One file:

```sh
ruby -Ilib -Itest test/actions_test.rb
```

## How it fits together

- `lib/vagrant-osmates/core/` runs `osmates` with `--json` and reads its output, error objects and exit statuses as [Write scripts](https://osmates.com/docs/api) describes. It doesn't load Vagrant.
- `lib/vagrant-osmates/action/` holds the steps of each Vagrant action. `action.rb` chains them with Vagrant's own steps.
- `plugin.rb`, `provider.rb`, `config.rb`, `cap.rb` and `synced_folder.rb` connect them to Vagrant's plugin API.

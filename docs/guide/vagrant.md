# Run Vagrant machines

Make Vagrant machines as clones of a template in your library, and manage them with `vagrant up`, `vagrant ssh` and `vagrant destroy`.

## Before you start

- [Add the command line](install.md#add-the-command-line).
- Install Vagrant 2.4 or later.
- Get a copy of the OSMates repository. The plugin is in its `integrations/vagrant` folder.
- [Make a template](templates.md#make-a-template) from a machine set up the way new machines should start.

## Install the plugin

From the repository's folder:

```sh
cd integrations/vagrant
gem build vagrant-osmates.gemspec
vagrant plugin install ./vagrant-osmates-0.1.0.gem
```

## Make a machine from a template

1. Put this in your project's `Vagrantfile`, with your template's name:

```ruby
Vagrant.configure("2") do |config|
  config.vm.provider :osmates do |osmates|
    osmates.template = "debian-dev"
  end
end
```

2. Start the machine and open a shell in it:

```sh
vagrant up --provider=osmates
vagrant ssh
```

The machine appears in the library, named after the project folder and the Vagrant machine, such as `web-default-3f9a`. To skip `--provider`, set `VAGRANT_DEFAULT_PROVIDER=osmates`.

`vagrant halt` shuts the guest down. `vagrant destroy` deletes the machine.

## Change CPUs and memory

Add them to the provider block:

```ruby
config.vm.provider :osmates do |osmates|
  osmates.template = "debian-dev"
  osmates.cpus = 4
  osmates.memory = "8G"
end
```

They apply at each `vagrant up` and `vagrant reload`. Without them, the machine keeps the template's. The [plugin's README](../../integrations/vagrant/README.md) lists every setting.

## Share folders and forward ports

The project folder appears at `/vagrant` in the guest. Each synced folder becomes a [shared folder](files.md#share-a-folder-of-your-mac):

```ruby
config.vm.synced_folder "data", "/srv/data", osmates__read_only: true
config.vm.network "forwarded_port", guest: 80, host: 8080
```

A writable folder that holds a Git repository gets a warning. Programs in the guest can change its hooks, which run on your Mac.

## Package a machine as a box

`vagrant package` writes a box that holds the machine's disk:

```sh
vagrant package --output web.box
vagrant box add --name web web.box
```

The first `vagrant up` from that box imports the disk as a template. Later machines clone it.

A disk box suits Linux. For Windows and macOS, use a box that names a template, as the [plugin's README](../../integrations/vagrant/README.md) shows. That template must exist on each Mac that uses the box.

## Reach macOS and Windows guests

Vagrant reaches a guest with ssh. macOS and Windows guests need an ssh server:

- macOS needs [Remote Login](ssh.md#turn-on-remote-login-in-macos). Provisioners that use `sudo` need it without a password.
- Windows needs [OpenSSH Server](ssh.md#add-openssh-server-to-windows). Set `config.vm.communicator = "winssh"`.

## Limits

- A Vagrant snapshot holds the disk, not the memory. Restoring one restarts the guest.
- Synced folders work on Linux and macOS guests only.
- Forwarded ports listen on `127.0.0.1` and `::1` only. Ports below 1024 are refused.
- OSMates Free runs two machines at once. Set `osmates.queue = true` to wait for one to stop.
- `vagrant box remove` leaves the template a disk box made. Delete it with `osmates vm delete <template>`.

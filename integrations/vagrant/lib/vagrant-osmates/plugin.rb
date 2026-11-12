begin
  require "vagrant"
rescue LoadError
  raise "vagrant-osmates is a Vagrant plugin. Install it with `vagrant plugin install vagrant-osmates`."
end

if Gem::Version.new(Vagrant::VERSION) < Gem::Version.new("2.4.0")
  raise "vagrant-osmates needs Vagrant 2.4.0 or later; this is Vagrant #{Vagrant::VERSION}."
end

module VagrantPlugins
  module OSMates
    class Plugin < ::Vagrant.plugin("2")
      name "OSMates"
      description "Runs Vagrant machines as OSMates clones of a template or of a box's disk, on an Apple silicon Mac."

      config(:osmates, :provider) do
        require_relative "config"
        Config
      end

      provider(:osmates, box_optional: true) do
        require_relative "provider"
        Provider
      end

      provider_capability(:osmates, :snapshot_list) do
        require_relative "cap"
        Cap
      end

      provider_capability(:osmates, :forwarded_ports) do
        require_relative "cap"
        Cap
      end

      synced_folder(:osmates, 10) do
        require_relative "synced_folder"
        SyncedFolder
      end

      guest_capability(:linux, :mount_osmates_shared_folder) do
        require_relative "cap"
        Cap
      end

      guest_capability(:darwin, :mount_osmates_shared_folder) do
        require_relative "cap"
        Cap
      end
    end
  end
end

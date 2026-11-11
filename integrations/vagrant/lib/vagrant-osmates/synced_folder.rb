require "vagrant"
require_relative "core"
require_relative "errors"

module VagrantPlugins
  module OSMates
    class SyncedFolder < ::Vagrant.plugin("2", :synced_folder)
      def usable?(machine, raise_error = false)
        return true if machine.provider_name == :osmates
        return false unless raise_error
        raise Errors::OSMatesError, "The osmates synced folder type works with the osmates provider only."
      end

      def prepare(machine, folders, _opts)
        Errors.translate do
          shares(machine).prepare(folders).each { |caution| machine.ui.warn(caution) }
        end
      end

      def enable(machine, folders, _opts)
        unless machine.guest.capability?(:mount_osmates_shared_folder)
          raise Errors::OSMatesError,
                "Synced folders of type osmates work in Linux and macOS guests. For this guest, add disabled: true " \
                "to each synced folder, such as config.vm.synced_folder \".\", \"/vagrant\", disabled: true."
        end
        Errors.translate do
          machine.ui.info("Linking synced folders to the machine's shares...")
          paths = shares(machine).guest_paths(folders)
          folders.each do |id, data|
            machine.ui.detail("#{data[:guestpath]} => #{data[:hostpath]}")
            machine.guest.capability(:mount_osmates_shared_folder, paths[id], data[:guestpath])
          end
        end
      end

      def cleanup(machine, _opts)
        return unless machine.id
        Errors.translate { shares(machine).cleanup }
      end

      private

      def shares(machine)
        Core::Shares.new(machine.provider.driver, machine.id, machine.data_dir)
      end
    end
  end
end

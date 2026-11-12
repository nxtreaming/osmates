require_relative "core"
require_relative "errors"

module VagrantPlugins
  module OSMates
    module Cap
      def self.snapshot_list(machine)
        return [] unless machine.id
        Errors.translate { machine.provider.driver.snapshots(machine.id).map { |record| record["name"] } }
      end

      def self.forwarded_ports(machine)
        return nil unless machine.id
        Errors.translate do
          info = machine.provider.driver.info(machine.id)
          Core::Driver.state_of(info) == :running ? Core::Forwards.host_ports(info) : nil
        end
      end

      def self.mount_osmates_shared_folder(machine, share_path, guest_path)
        machine.communicate.sudo(Core::Mount.script(share_path, guest_path))
      end
    end
  end
end

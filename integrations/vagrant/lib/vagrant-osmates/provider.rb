require "vagrant"
require "vagrant/util/env"
require "vagrant/util/keypair"
require "vagrant/util/platform"
require "vagrant/util/safe_exec"
require_relative "action"
require_relative "core"
require_relative "errors"

module VagrantPlugins
  module OSMates
    # Vagrant's installer sets variables for its own Ruby; osmates and the ssh it runs get the person's environment.
    class VagrantRunner < Core::Runner
      def capture(argv, stdin: nil)
        ::Vagrant::Util::Env.with_clean_env { super(argv, stdin: stdin) }
      end

      def attached(argv)
        ::Vagrant::Util::Env.with_clean_env { super(argv) }
      end

      def replace(argv)
        ::Vagrant::Util::Env.with_clean_env { ::Vagrant::Util::SafeExec.exec(*argv) }
      end
    end

    class Provider < ::Vagrant.plugin("2", :provider)
      def self.usable?(raise_error = false)
        return true if ::Vagrant::Util::Platform.darwin? && Core::Locator.find
        return false unless raise_error
        raise Errors::OSMatesError,
              "OSMates runs machines on a Mac with OSMates installed. Turn on osmates in Terminal in " \
              "OSMates > Settings… > Command Line, then open a new Terminal window."
      end

      def initialize(machine)
        @machine = machine
      end

      def driver
        @driver ||= Core::Driver.new(Core::CLI.new(Core::Locator.find || "osmates", runner: VagrantRunner.new))
      end

      def action(name)
        method = "action_#{name}"
        Action.respond_to?(method) ? Action.send(method) : nil
      end

      # Returns the openssh public and private halves of a new key for the machine.
      def key_pair
        _, private_key, public_key = ::Vagrant::Util::Keypair.create(type: :ed25519)
        [public_key, private_key]
      end

      def state
        id = Errors.translate { @machine.id && driver.state(@machine.id) } || :not_created
        # A machine deleted outside Vagrant is not created any more, as in Vagrant's own providers.
        @machine.id = nil if id == :not_created && @machine.id
        short, long = Core::States.describe(id)
        long = long.sub("<machine>", @machine.id.to_s) if @machine.id
        id = ::Vagrant::MachineState::NOT_CREATED_ID if id == :not_created
        ::Vagrant::MachineState.new(id, short, long)
      end

      def ssh_info
        return nil unless @machine.id
        Errors.translate do
          Core::SSH.info(driver.info(@machine.id), guest_port: @machine.config.ssh.guest_port)
        end
      end

      def to_s
        "OSMates (#{@machine.id || "new"})"
      end
    end
  end
end

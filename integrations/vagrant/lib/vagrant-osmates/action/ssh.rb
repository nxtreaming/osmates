require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # `vagrant ssh` goes through `osmates ssh`: the machine's own key and the host key OSMates pinned.
      class SSHShell
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          options = env[:ssh_opts] || {}
          user = options[:plain_mode] ? nil : machine.config.ssh.username
          machine.provider.driver.cli.replace(
            *Core::SSH.shell(machine.id, user: user, extra_args: options[:extra_args]))
        end
      end

      class SSHCommand
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          options = env[:ssh_opts] || {}
          winssh = machine.config.vm.communicator == :winssh
          shell = winssh ? machine.config.winssh.shell : machine.config.ssh.shell
          args = Core::SSH.command(
            machine.id, command: env[:ssh_run_command], shell: shell, user: machine.config.ssh.username,
                        extra_args: options[:extra_args], tty: env[:tty] && !winssh)
          env[:ssh_run_exit_status] = machine.provider.driver.cli.attached(*args)
          @app.call(env)
        end
      end
    end
  end
end

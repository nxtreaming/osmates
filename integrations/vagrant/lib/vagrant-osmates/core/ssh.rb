require "base64"

module VagrantPlugins
  module OSMates
    module Core
      module SSH
        LOOPBACK = %w[localhost 127.0.0.1 ::1].freeze

        # Vagrant's own ssh reaches the guest through the forward of its ssh port, with the key in .vagrant.
        def self.info(info, guest_port:)
          return nil unless info && info.dig("status", "state") == "running"
          status = Array(info["forwards"]).find { |candidate| ssh_forward?(candidate, guest_port) }
          return nil unless status
          found = { host: "127.0.0.1", port: Integer(status["forward"]["hostPort"]) }
          user = info.dig("configuration", "account", "user")
          found[:username] = user if user.is_a?(String) && !user.empty?
          found
        end

        def self.ssh_forward?(status, guest_port)
          forward = status["forward"] || {}
          status["state"] == "listening" && forward["guestPort"] == guest_port &&
            forward.fetch("transport", "tcp") == "tcp" && LOOPBACK.include?(forward.fetch("guest", "localhost"))
        end

        def self.shell(machine, user: nil, extra_args: [])
          args = ["ssh", machine]
          args += ["--user", user] if user
          extra = Array(extra_args)
          extra.empty? ? args : args + ["--", *extra]
        end

        def self.command(machine, command:, shell:, user: nil, extra_args: [], tty: false)
          extra = Array(extra_args).dup
          extra << "-t" if tty && !extra.include?("-t") && !extra.include?("-T")
          args = ["ssh", machine]
          args += ["--user", user] if user
          args + ["--", *extra, remote(command, shell)]
        end

        # The same wrapping Vagrant's own `vagrant ssh -c` gives a command for each shell.
        def self.remote(command, shell)
          case shell
          when "cmd"
            "cmd /C #{command} "
          when "powershell"
            script = "$ProgressPreference = \"SilentlyContinue\"; #{command}"
            "powershell -encodedCommand #{Base64.strict_encode64(script.encode(Encoding::UTF_16LE))}"
          else
            "#{shell} -c '#{command.gsub("'", %q('\\\\''))}'"
          end
        end

        private_class_method :ssh_forward?
      end
    end
  end
end

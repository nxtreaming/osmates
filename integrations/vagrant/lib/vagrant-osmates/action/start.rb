require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # Starts the machine, or resumes it from saved memory, and waits for its guest agent.
      class Start
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          config = machine.provider_config
          resuming = machine.state.id == :suspended
          message = resuming ? "Resuming the machine..." : "Starting the machine and waiting for its guest agent..."
          env[:ui].info(message)
          machine.provider.driver.start(machine.id, window: config.gui, queue: config.queue)
          @app.call(env)
        end
      end

      # A machine paused in its window or with `osmates vm pause` goes on where it was.
      class Resume
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info("Resuming the paused machine...")
          machine.provider.driver.resume(machine.id)
          @app.call(env)
        end
      end

      # Vagrant's ssh signs in with a key of this machine's in .vagrant, which the guest agent authorizes in the guest.
      class GrantKey
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          # A key the Vagrantfile or the box names is already authorized in the guest, as a packaged box's is.
          return @app.call(env) if machine.config.ssh.private_key_path
          driver = machine.provider.driver
          details = (driver.info(machine.id) || {})["configuration"] || {}
          system = details["operatingSystem"]
          user = machine.config.ssh.username || details.dig("account", "user")
          program = Core::KeyGrant.program(system, public_key(machine))
          result = driver.exec(machine.id, program, user: Core::KeyGrant.as_account?(system) ? user : nil)
          unless result.exit_code == 0
            reason = result.stderr.strip
            reason = "it exited with status #{result.exit_code.inspect}" if reason.empty?
            raise Core::Error, "The guest agent could not authorize Vagrant's key for #{user}: #{reason}"
          end
          @app.call(env)
        end

        private

        def public_key(machine)
          path = machine.data_dir.join("private_key")
          public_path = machine.data_dir.join("private_key.pub")
          unless path.file? && public_path.file?
            public_text, private_text = machine.provider.key_pair
            path.open("w", 0o600) { |file| file.write(private_text) }
            public_path.write("#{public_text}\n")
          end
          public_path.read.strip
        end
      end
    end
  end
end

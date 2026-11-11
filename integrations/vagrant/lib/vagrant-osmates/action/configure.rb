require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # Applies cpus and memory before a boot, so that a change in the Vagrantfile takes effect at `vagrant reload`.
      class Configure
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          config = machine.provider_config
          details = (machine.provider.driver.info(machine.id) || {})["configuration"] || {}
          options = []
          options += ["--cpus", config.cpus.to_s] if config.cpus && details["cpuCount"] != config.cpus
          memory = config.memory && Core::Settings.memory(config.memory)
          if memory && details["memorySize"] != Core::Settings.memory_bytes(memory)
            options += ["--memory", memory]
          end
          unless options.empty?
            changes = options.each_slice(2).map { |option, value| "#{option.delete("-")} #{value}" }
            env[:ui].info("Setting #{changes.join(", ")}...")
            machine.provider.driver.set(machine.id, *options)
          end
          @app.call(env)
        end
      end
    end
  end
end

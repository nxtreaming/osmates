require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # Tells Vagrant's collision check which Mac ports other OSMates machines forward.
      class PreparePortCollisions
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          machines = machine.provider.driver.machines
          env[:port_collision_extra_in_use] = Core::Forwards.used_by_others(machines, machine.id)
          @app.call(env)
        end
      end

      # Makes the machine's forwards those of config.vm.network "forwarded_port", the ssh port among them.
      class ForwardPorts
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          driver = machine.provider.driver
          wanted = Core::Forwards.wanted(machine.config.vm.networks)
          remove, add = Core::Forwards.plan(wanted, Core::Forwards.of(driver.info(machine.id)))
          unless add.empty?
            env[:ui].info("Forwarding ports:")
            wanted.each { |forward| env[:ui].detail("#{forward.guest_port} (guest) => #{forward.host_port} (Mac)") }
          end
          driver.change_forwards(machine.id, remove: remove, add: add)
          @app.call(env)
        end
      end
    end
  end
end

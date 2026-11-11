require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # OSMates shuts the guest down itself and turns it off after 30 seconds, except while Windows installs updates.
      class Stop
        # Windows may install updates for up to 2 hours while it shuts down.
        LIMIT = 2 * 60 * 60 + 5 * 60
        FORCED_LIMIT = 3 * 60

        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          state = machine.state.id
          unless %i[stopped failed not_created].include?(state)
            force = env[:force_halt] == true
            env[:ui].info(force ? "Turning the machine off..." : "Shutting the machine down...")
            driver = machine.provider.driver
            driver.stop(machine.id, force: force, discard: state == :suspended)
            driver.wait_for(machine.id, timeout: force ? FORCED_LIMIT : LIMIT) do |info|
              %i[stopped not_created failed].include?(Core::Driver.state_of(info))
            end
          end
          @app.call(env)
        end
      end

      class Suspend
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info("Saving the machine's memory...")
          machine.provider.driver.suspend(machine.id)
          @app.call(env)
        end
      end

      # Deletes the machine even when its stop fails, and also when the person presses Control-C meanwhile.
      class Destroy
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          driver = machine.provider.driver
          id = machine.id
          stopped = false
          begin
            stopped = stop(env, driver, id)
          ensure
            turn_off(env, driver, id) unless stopped
            env[:ui].info("Deleting the machine...")
            delete(driver, id)
            machine.id = nil
          end
          @app.call(env)
        end

        private

        def stop(env, driver, id)
          state = driver.state(id)
          return true if %i[stopped failed not_created].include?(state)
          graceful = env[:force_halt] == false
          env[:ui].info(graceful ? "Shutting the machine down..." : "Turning the machine off...")
          driver.stop(id, force: !graceful, discard: true)
          true
        rescue Core::Error => e
          env[:ui].warn("The machine did not stop: #{e.message}")
          false
        end

        # `vm delete` refuses a machine that still runs, so a stop that failed or was cut short is forced.
        def turn_off(env, driver, id)
          driver.stop(id, force: true, discard: true)
        rescue Core::Error => e
          env[:ui].warn("The machine could not be turned off: #{e.message}")
        end

        # `vm delete` waits for a machine that is shutting down, so a stop that is still going does not keep it.
        def delete(driver, id)
          driver.delete(id)
        rescue Core::CommandFailed => e
          raise unless e.code == "noSuchMachine" || driver.info(id).nil?
        end
      end
    end
  end
end

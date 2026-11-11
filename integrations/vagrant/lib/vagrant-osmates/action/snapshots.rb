require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # A snapshot holds the machine's disk; restoring one boots the machine from it.
      class SnapshotSave
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info("Taking the snapshot #{env[:snapshot_name]}...")
          machine.provider.driver.create_snapshot(machine.id, env[:snapshot_name])
          @app.call(env)
        end
      end

      class SnapshotRestore
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          driver = machine.provider.driver
          env[:ui].info("Returning the machine to the snapshot #{env[:snapshot_name]}...")
          driver.revert(machine.id, Snapshots.id(driver, machine.id, env[:snapshot_name]))
          @app.call(env)
        end
      end

      class SnapshotDelete
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          driver = machine.provider.driver
          env[:ui].info("Deleting the snapshot #{env[:snapshot_name]}...")
          driver.delete_snapshot(machine.id, Snapshots.id(driver, machine.id, env[:snapshot_name]))
          @app.call(env)
        end
      end

      module Snapshots
        def self.id(driver, machine_id, name)
          record = driver.snapshot_named(machine_id, name)
          raise Core::Error, "The machine has no snapshot named #{name}." unless record
          record.fetch("id")
        end
      end
    end
  end
end

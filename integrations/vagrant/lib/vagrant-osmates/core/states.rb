module VagrantPlugins
  module OSMates
    module Core
      module States
        DESCRIPTIONS = {
          not_created: ["not created", "The machine doesn't exist in OSMates. Run `vagrant up` to make it."],
          starting: ["starting", "The machine is starting."],
          running: ["running", "The machine is running. Run `vagrant ssh` to open a shell, or `vagrant halt` to " \
                               "shut it down."],
          paused: ["paused", "The machine is paused. Resume it in its window or with `osmates vm resume`."],
          stopping: ["stopping", "The machine is shutting down."],
          stopped: ["stopped", "The machine is shut down. Run `vagrant up` to start it."],
          suspended: ["suspended", "The machine's memory is saved. Run `vagrant up` or `vagrant resume` to go on " \
                                   "where it was."],
          failed: ["failed", "The machine stopped with an error. `osmates vm info <machine>` says why."],
          offline: ["offline", "The volume that holds the machine isn't attached. Attach it and try again."],
          unknown: ["unknown", "OSMates reports a state this provider doesn't know. Update vagrant-osmates."]
        }.freeze

        def self.describe(state)
          DESCRIPTIONS.fetch(state, DESCRIPTIONS[:unknown])
        end
      end
    end
  end
end

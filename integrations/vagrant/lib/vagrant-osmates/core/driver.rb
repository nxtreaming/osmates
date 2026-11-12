require "base64"
require_relative "cli"
require_relative "errors"

module VagrantPlugins
  module OSMates
    module Core
      class TimedOut < Error; end

      class Driver
        STATES = %w[starting running paused stopping stopped failed suspended offline].freeze
        ExecResult = Struct.new(:exit_code, :signal, :stdout, :stderr, :timed_out)

        attr_reader :cli

        def initialize(cli, sleeper: ->(seconds) { sleep(seconds) },
                       clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          @cli = cli
          @sleeper = sleeper
          @clock = clock
        end

        def self.state_of(info)
          return :not_created unless info
          state = info.dig("status", "state")
          # Output can gain values; one this provider doesn't know is shown as unknown.
          STATES.include?(state) ? state.to_sym : :unknown
        end

        def info(machine)
          @cli.json("vm", "info", machine)
        rescue CommandFailed => e
          raise unless e.code == "noSuchMachine"
          nil
        end

        def state(machine)
          self.class.state_of(info(machine))
        end

        def machines
          Array(@cli.json("vm", "list")["machines"])
        end

        def templates
          Array(@cli.json("template", "list"))
        end

        def clone(source, name, snapshot: nil)
          args = ["vm", "clone", source, name]
          args += ["--snapshot", snapshot] if snapshot
          @cli.json(*args)
        end

        def import(path, name:, user: nil)
          args = ["vm", "import", path, "--name", name, "--new-identity"]
          args += ["--user", user] if user
          @cli.json(*args)
        end

        def make_template(machine)
          @cli.json("template", "make", machine)
        end

        def set(machine, *options)
          @cli.json("vm", "set", machine, *options)
        end

        def change_forwards(machine, remove:, add:)
          return nil if remove.empty? && add.empty?
          set(machine, *remove.flat_map { |key| ["--unforward", key] }, *add.flat_map { |spec| ["--forward", spec] })
        end

        def share(machine, name, folder, read_only: false, events: true)
          options = ["--share", "#{name}=#{folder}"]
          options << "--read-only" if read_only
          options << "--no-events" unless events
          set(machine, *options)
        end

        def unshare(machine, names)
          return nil if names.empty?
          set(machine, *names.flat_map { |name| ["--unshare", name] })
        end

        def start(machine, window: false, queue: false)
          args = ["vm", "start", machine, "--wait", "agent"]
          args << "--no-window" unless window
          args << "--queue" if queue
          @cli.run(*args)
        end

        def stop(machine, force: false, discard: false)
          args = ["vm", "stop", machine]
          args << "--force" if force
          args << "--discard" if discard
          @cli.run(*args)
        end

        def suspend(machine)
          @cli.json("vm", "suspend", machine)
        end

        def resume(machine)
          @cli.run("vm", "resume", machine)
        end

        def delete(machine)
          @cli.run("vm", "delete", machine)
        end

        def wait_for(machine, timeout:, interval: 1)
          deadline = @clock.call + timeout
          loop do
            found = info(machine)
            return found if yield(found)
            if @clock.call >= deadline
              raise TimedOut, "#{machine} did not reach the state Vagrant waits for in #{timeout} seconds."
            end
            @sleeper.call(interval)
          end
        end

        def snapshots(machine)
          Array(@cli.json("snapshot", "list", machine)).map { |details| details["record"] }.compact
        end

        # Names can repeat in OSMates; Vagrant means the newest snapshot of that name.
        def snapshot_named(machine, name)
          snapshots(machine).select { |record| record["name"] == name }.max_by { |record| record["createdAt"].to_s }
        end

        def create_snapshot(machine, name)
          @cli.json("snapshot", "create", machine, "--name", name)
        end

        def revert(machine, snapshot_id)
          @cli.run("snapshot", "revert", machine, snapshot_id)
        end

        def delete_snapshot(machine, snapshot_id)
          @cli.run("snapshot", "delete", machine, snapshot_id)
        end

        def exec(machine, program, user: nil)
          args = ["vm", "exec", machine]
          args += ["--user", user] if user
          result = @cli.json(*args, "--", *program)
          ExecResult.new(
            result["exitCode"], result["signal"], decode(result["standardOutput"]), decode(result["standardError"]),
            result["timedOut"] == true)
        end

        def export(machine, file, format: "qcow2")
          @cli.json("vm", "export", machine, file, "--format", format)
        end

        private

        def decode(text)
          Base64.decode64(text.to_s).force_encoding(Encoding::UTF_8)
        end
      end
    end
  end
end

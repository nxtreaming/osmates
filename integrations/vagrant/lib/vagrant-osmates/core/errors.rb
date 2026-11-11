module VagrantPlugins
  module OSMates
    module Core
      class Error < StandardError; end

      class CommandFailed < Error
        attr_reader :command, :status, :code, :kind, :problem, :actions

        def initialize(command:, status:, problem:, code: nil, kind: nil, actions: [])
          @command = command
          @status = status
          @problem = problem
          @code = code
          @kind = kind
          @actions = actions
          super(describe)
        end

        def temporary?
          kind == "temporary"
        end

        private

        def describe
          lines = ["`#{command}` failed: #{problem}"]
          steps = actions.map { |action| step(action) }.compact
          lines << "Steps that may fix it:" unless steps.empty?
          (lines + steps).join("\n")
        end

        def step(action)
          target = action["command"] || action["url"]
          return nil unless target
          caution = action["destructive"] ? " (destructive)" : ""
          "  #{action["purpose"]}: #{target}#{caution}"
        end
      end
    end
  end
end

require "json"
require_relative "errors"
require_relative "runner"

module VagrantPlugins
  module OSMates
    module Core
      class CLI
        GROUPS = %w[vm snapshot template job ssh-config].freeze
        KINDS = { 65 => "wrongInput", 75 => "temporary" }.freeze

        attr_reader :path

        def initialize(path, runner: Runner.new)
          @path = path
          @runner = runner
        end

        def json(*args, stdin: nil)
          program = args.index("--")
          result = capture(program ? args.dup.insert(program, "--json") : args + ["--json"], stdin)
          raise failure(args, result) unless result.status.zero?
          begin
            JSON.parse(result.stdout)
          rescue JSON::ParserError => e
            raise CommandFailed.new(
              command: label(args), status: 0, problem: "its output is not JSON (#{e.message.lines.first.strip}).")
          end
        end

        def run(*args, stdin: nil)
          result = capture(args, stdin)
          raise failure(args, result) unless result.status.zero?
          result.stdout
        end

        def attached(*args)
          @runner.attached(argv(args))
        rescue SystemCallError => e
          raise missing(args, e)
        end

        def replace(*args)
          @runner.replace(argv(args))
        rescue SystemCallError => e
          raise missing(args, e)
        end

        def argv(args)
          [@path, *args.map(&:to_s)]
        end

        private

        def capture(args, stdin)
          @runner.capture(argv(args), stdin: stdin)
        rescue SystemCallError => e
          raise missing(args, e)
        end

        # With --json the last line of standard error is the error object; other commands fail with text.
        def failure(args, result)
          error = error_object(result.stderr)
          return described(args, result.status, error) if error
          text = result.stderr.strip
          text = "it exited with status #{result.status}." if text.empty?
          CommandFailed.new(command: label(args), status: result.status, problem: text, kind: KINDS[result.status])
        end

        def described(args, status, error)
          CommandFailed.new(
            command: label(args), status: status, problem: error["message"].to_s, code: error["code"],
            kind: error["kind"], actions: Array(error["actions"]).select { |action| action.is_a?(Hash) })
        end

        def error_object(stderr)
          line = stderr.lines.map(&:strip).reject(&:empty?).last
          return nil unless line && line.start_with?("{")
          parsed = JSON.parse(line)
          parsed["error"] if parsed.is_a?(Hash) && parsed["error"].is_a?(Hash)
        rescue JSON::ParserError
          nil
        end

        def label(args)
          words = args.map(&:to_s).take_while { |arg| !arg.start_with?("-") }
          count = GROUPS.include?(words.first) ? 2 : 1
          (["osmates"] + words.first(count)).join(" ")
        end

        def missing(args, error)
          CommandFailed.new(
            command: label(args), status: 127,
            problem: "#{@path} could not run (#{error.message}). Turn on osmates in Terminal in " \
                     "OSMates > Settings… > Command Line.")
        end
      end
    end
  end
end

require "open3"

module VagrantPlugins
  module OSMates
    module Core
      class Runner
        Result = Struct.new(:status, :stdout, :stderr)

        def capture(argv, stdin: nil)
          stdout, stderr, status = Open3.capture3(*argv, stdin_data: stdin.to_s, binmode: true)
          Result.new(exit_code(status), utf8(stdout), utf8(stderr))
        end

        def attached(argv)
          Process.wait(Process.spawn(*argv))
          exit_code($?)
        end

        def replace(argv)
          Kernel.exec(*argv)
        end

        private

        def exit_code(status)
          status.exitstatus || 128 + status.termsig.to_i
        end

        def utf8(text)
          text.force_encoding(Encoding::UTF_8)
        end
      end
    end
  end
end

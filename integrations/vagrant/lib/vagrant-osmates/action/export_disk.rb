require "json"
require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # `vagrant package` puts the machine's disk in the box, with a metadata.json that names it.
      class ExportDisk
        DISK = "disk.qcow2".freeze

        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          driver = machine.provider.driver
          details = (driver.info(machine.id) || {})["configuration"] || {}
          if details["operatingSystem"] == "macOS"
            raise Core::Error, "A macOS machine doesn't start from its disk alone. Make it a template with " \
                               "`osmates template make` and add a box whose metadata.json names it."
          end
          directory = env["export.temp_dir"]
          env[:ui].info("Exporting the machine's disk...")
          driver.export(machine.id, File.join(directory, DISK), format: "qcow2")
          metadata = { "provider" => "osmates", "architecture" => "arm64", "disk" => DISK }
          user = details.dig("account", "user")
          metadata["user"] = user if user.is_a?(String) && !user.empty?
          File.write(File.join(directory, "metadata.json"), JSON.generate(metadata))
          @app.call(env)
        end
      end
    end
  end
end

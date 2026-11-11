require "json"
require "pathname"
require_relative "errors"
require_relative "names"

module VagrantPlugins
  module OSMates
    module Core
      class ShareFailed < Error; end

      # Vagrant's synced folders as OSMates shares, which the guest agent mounts and Vagrant links to their guest paths.
      class Shares
        RECORD = "osmates_shares.json".freeze

        def initialize(driver, machine_id, data_dir)
          @driver = driver
          @machine_id = machine_id
          @record = Pathname.new(data_dir.to_s).join(RECORD)
        end

        def self.names(folders)
          taken = []
          folders.each_with_object({}) do |(id, data), names|
            name = Names.share(data[:guestpath])
            if taken.include?(name.downcase)
              name = "#{name[0, Names::SHARE_LIMIT - 9]}-#{Names.digest(id, data[:guestpath])}"
            end
            taken << name.downcase
            names[id] = name
          end
        end

        # Returns a caution for each writable share that holds a Git repository.
        def prepare(folders)
          names = self.class.names(folders)
          stale = recorded.reject { |name| names.values.map(&:downcase).include?(name.downcase) }
          @driver.unshare(@machine_id, stale)
          latest = nil
          names.each do |id, name|
            data = folders[id]
            latest = @driver.share(
              @machine_id, name, data[:hostpath], read_only: data[:read_only] == true, events: data[:events] != false)
          end
          remember(names.values)
          cautions(latest, folders, names)
        end

        def guest_paths(folders, timeout: 60)
          names = self.class.names(folders)
          info = @driver.wait_for(@machine_id, timeout: timeout) { |found| settled?(found, names.values) }
          names.each_with_object({}) do |(id, name), paths|
            status = share_status(info, name)
            reason = status["unmounted"] || status["problem"]
            raise ShareFailed, "The guest did not mount the share #{name}: #{reason}" if reason
            paths[id] = status["guestPath"]
          end
        rescue TimedOut
          raise ShareFailed,
                "The guest agent did not mount the shares #{names.values.join(", ")} within #{timeout} seconds."
        end

        def cleanup
          @driver.unshare(@machine_id, recorded)
          remember([])
        end

        def recorded
          return [] unless @record.file?
          Array(JSON.parse(@record.read))
        rescue JSON::ParserError
          []
        end

        private

        def remember(names)
          @record.dirname.mkpath
          @record.write(JSON.generate(names))
        end

        def settled?(info, names)
          names.all? do |name|
            status = share_status(info, name)
            status["guestPath"] || status["unmounted"] || status["problem"]
          end
        end

        def share_status(info, name)
          Array(info && info["shares"]).find { |status| status.dig("share", "name") == name } || {}
        end

        def cautions(info, folders, names)
          holding = Array(info && info["repositoryShares"]).map(&:downcase)
          names.select { |id, name| holding.include?(name.downcase) && folders[id][:read_only] != true }.map do |id, _|
            "The machine can change #{folders[id][:hostpath]}, which holds a Git repository. Git hooks and editor " \
              "tasks in it run on your Mac. Add `osmates__read_only: true` to the synced folder if the machine " \
              "only reads it."
          end
        end
      end

      module Mount
        # A link keeps working when the guest agent mounts its shares again, as a bind mount would not.
        def self.script(share_path, guest_path)
          source = quote(share_path)
          target = quote(guest_path)
          full = quote("#{guest_path} holds files, so Vagrant can't link the synced folder there.")
          file = quote("#{guest_path} is a file, so Vagrant can't link the synced folder there.")
          <<~SH
            set -e
            if [ -L #{target} ]; then rm #{target}
            elif [ -d #{target} ]; then rmdir #{target} 2>/dev/null || { echo #{full} >&2; exit 1; }
            elif [ -e #{target} ]; then echo #{file} >&2; exit 1
            fi
            mkdir -p "$(dirname #{target})"
            ln -s #{source} #{target}
          SH
        end

        def self.quote(text)
          "'#{text.to_s.gsub("'", %q('\\\\''))}'"
        end
      end
    end
  end
end

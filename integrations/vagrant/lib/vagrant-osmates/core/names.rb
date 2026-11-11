require "digest"
require "securerandom"

module VagrantPlugins
  module OSMates
    module Core
      module Names
        MACHINE_LIMIT = 63
        SHARE_LIMIT = 64
        MACHINE = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/.freeze
        WINDOWS_DEVICES = (%w[CON PRN AUX NUL] + (1..9).flat_map { |n| ["COM#{n}", "LPT#{n}"] }).freeze

        def self.machine?(name)
          MACHINE.match?(name.to_s)
        end

        def self.machine(project, machine, suffix: SecureRandom.hex(2))
          fit(slug("#{project}-#{machine}"), suffix)
        end

        def self.box_template(box_name, box_version, fingerprint)
          fit(slug("vagrant-#{box_name}-#{box_version}"), fingerprint)
        end

        def self.digest(*parts)
          Digest::SHA256.hexdigest(parts.join("\0"))[0, 8]
        end

        # A share's name is also a folder name in Windows guests, so it keeps to the names Windows takes.
        def self.share(guestpath)
          parts = guestpath.to_s.split(%r{[/\\]+}).reject(&:empty?)
          name = parts.join("-").gsub(/[^A-Za-z0-9 ._-]+/, "-").squeeze("-").gsub(/\A[-. ]+|[-. ]+\z/, "")
          name = "root" if name.empty?
          name = "vagrant-#{name}" if WINDOWS_DEVICES.include?(name.split(".").first.upcase)
          return name if name.length <= SHARE_LIMIT
          "#{name[0, SHARE_LIMIT - 9].sub(/[-. ]+\z/, "")}-#{digest(guestpath)}"
        end

        def self.slug(text)
          text.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
        end

        def self.fit(base, suffix)
          base = "vagrant" if base.empty?
          room = MACHINE_LIMIT - suffix.length - 1
          "#{base[0, room].sub(/-+\z/, "")}-#{suffix}"
        end
      end
    end
  end
end

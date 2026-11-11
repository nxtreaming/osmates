require_relative "names"

module VagrantPlugins
  module OSMates
    module Core
      module Settings
        MEMORY = /\A([1-9][0-9]*)([MG])\z/i.freeze

        def self.errors(name: nil, template: nil, snapshot: nil, cpus: nil, memory: nil, gui: false, queue: false)
          errors = []
          if name && !Names.machine?(name)
            errors << "name must be 1 to 63 lowercase letters, digits and hyphens, and not start or end with a hyphen."
          end
          errors << "template must name a template or machine in OSMates." if template && !text?(template)
          errors << "snapshot must name a snapshot of the template." if snapshot && !text?(snapshot)
          errors << "cpus must be a whole number above 0." if cpus && !(cpus.is_a?(Integer) && cpus > 0)
          errors << "memory must be megabytes, such as 4096, or a size such as \"4G\"." if memory && !memory(memory)
          errors << "gui must be true or false." unless [true, false].include?(gui)
          errors << "queue must be true or false." unless [true, false].include?(queue)
          errors
        end

        # Vagrant's providers take memory in megabytes; osmates takes a size with its unit.
        def self.memory(value)
          case value
          when Integer then value > 0 ? "#{value}M" : nil
          when String then MEMORY.match?(value.strip) ? value.strip.upcase : nil
          end
        end

        def self.memory_bytes(size)
          number, unit = MEMORY.match(size).captures
          Integer(number) * (unit.upcase == "G" ? 1 << 30 : 1 << 20)
        end

        def self.text?(value)
          value.is_a?(String) && !value.strip.empty?
        end

        private_class_method :text?
      end
    end
  end
end

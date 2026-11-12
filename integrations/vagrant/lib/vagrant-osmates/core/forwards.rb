require "set"
require_relative "errors"

module VagrantPlugins
  module OSMates
    module Core
      class ForwardInvalid < Error; end

      module Forwards
        LOOPBACK = [nil, "", "127.0.0.1", "localhost", "::1"].freeze
        # What Vagrant's port collision check compares a forward's host_ip with: OSMates listens on both loopbacks.
        LISTENS_ON = Set.new(["*", "127.0.0.1", "::1", "localhost"]).freeze

        Forward = Struct.new(:transport, :host_port, :guest, :guest_port) do
          def key
            transport == "udp" ? "#{host_port}/udp" : host_port.to_s
          end

          def spec
            target = guest == "localhost" ? "" : "#{guest.include?(":") ? "[#{guest}]" : guest}:"
            "#{host_port}:#{target}#{guest_port}#{transport == "udp" ? "/udp" : ""}"
          end
        end

        def self.from_osmates(forward)
          Forward.new(
            forward.fetch("transport", "tcp"), Integer(forward.fetch("hostPort")), forward.fetch("guest", "localhost"),
            Integer(forward.fetch("guestPort")))
        end

        def self.from_vagrant(options)
          unless LOOPBACK.include?(options[:host_ip])
            raise ForwardInvalid,
                  "The forwarded port #{options[:host]} asks for host_ip #{options[:host_ip]}. OSMates forwards " \
                  "listen on 127.0.0.1 and ::1 only, so leave host_ip out or set it to 127.0.0.1."
          end
          transport = options[:protocol].to_s.empty? ? "tcp" : options[:protocol].to_s
          guest = options[:guest_ip].to_s.empty? ? "localhost" : options[:guest_ip].to_s
          Forward.new(transport, Integer(options[:host]), guest, Integer(options[:guest]))
        end

        def self.wanted(networks)
          networks.select { |type, options| type == :forwarded_port && !options[:disabled] }
                  .map { |_, options| from_vagrant(options) }
        end

        def self.of(info)
          configuration = info && info["configuration"] || {}
          Array(configuration["forwards"]).map { |forward| from_osmates(forward) }
        end

        # A forward of a port already forwarded replaces its target, so only ports that go away are removed.
        def self.plan(wanted, current)
          wanted_keys = wanted.map(&:key)
          remove = current.map(&:key).reject { |key| wanted_keys.include?(key) }
          add = wanted.reject { |forward| current.include?(forward) }.map(&:spec)
          [remove, add]
        end

        # Ports other machines forward, for Vagrant's collision check.
        def self.used_by_others(machines, machine_id)
          machines.each_with_object({}) do |machine, used|
            configuration = machine["configuration"] || {}
            next if configuration["id"] == machine_id
            Array(configuration["forwards"]).each do |forward|
              used[Integer(forward["hostPort"])] = LISTENS_ON.dup
            end
          end
        end

        def self.host_ports(info)
          Array(info && info["forwards"]).each_with_object({}) do |status, ports|
            forward = status["forward"] || {}
            ports[Integer(forward["hostPort"])] = Integer(forward["guestPort"]) if forward["hostPort"]
          end
        end
      end
    end
  end
end

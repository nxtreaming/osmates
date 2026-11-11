require "vagrant"
require_relative "core"

module VagrantPlugins
  module OSMates
    class Config < ::Vagrant.plugin("2", :config)
      ATTRIBUTES = %i[name template snapshot cpus memory gui queue].freeze

      attr_accessor(*ATTRIBUTES)

      def initialize
        ATTRIBUTES.each { |attribute| instance_variable_set("@#{attribute}", UNSET_VALUE) }
      end

      def finalize!
        %i[name template snapshot cpus memory].each do |attribute|
          instance_variable_set("@#{attribute}", nil) if instance_variable_get("@#{attribute}") == UNSET_VALUE
        end
        @gui = false if @gui == UNSET_VALUE
        @queue = false if @queue == UNSET_VALUE
      end

      def validate(_machine)
        errors = Core::Settings.errors(
          name: name, template: template, snapshot: snapshot, cpus: cpus, memory: memory, gui: gui, queue: queue)
        { "OSMates provider" => errors }
      end
    end
  end
end

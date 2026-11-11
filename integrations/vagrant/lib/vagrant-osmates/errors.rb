require "vagrant"
require_relative "core"

module VagrantPlugins
  module OSMates
    module Errors
      # Vagrant prints a VagrantError's message without a stack trace; osmates' messages are already for people.
      class OSMatesError < ::Vagrant::Errors::VagrantError
        def initialize(message = nil)
          @text = message.to_s
          super()
        end

        def error_message
          @text
        end
      end

      def self.translate
        yield
      rescue Core::Error => e
        raise OSMatesError, e.message
      end
    end

    module Action
      class TranslateErrors
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          Errors.translate { @app.call(env) }
        end
      end
    end
  end
end

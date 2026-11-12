require_relative "../core"

module VagrantPlugins
  module OSMates
    module Action
      # Clones the template the provider block or the box names; a box with a disk is imported as a template first.
      class Create
        TAKEN = %w[machineExists creationExists].freeze

        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          config = machine.provider_config
          driver = machine.provider.driver
          source = config.template || box_template(env, driver)
          name = config.name || Core::Names.machine(env[:root_path].basename.to_s, machine.name)
          if driver.info(name)
            raise Core::Error, "OSMates already has a machine named #{name}. Set another name in the provider " \
                               "block, or delete that machine with `osmates vm delete #{name}`."
          end
          at = config.snapshot ? " at its snapshot #{config.snapshot}" : ""
          env[:ui].info("Cloning #{source}#{at} as #{name}...")
          made = making(env, driver, name) { driver.clone(source, name, snapshot: config.snapshot) }
          machine.id = made.fetch("id")
          @app.call(env)
        end

        # As Vagrant's own providers do, an unexpected failure later in `vagrant up` takes the new machine away.
        def recover(env)
          machine = env[:machine]
          return unless machine && machine.id && env[:destroy_on_error]
          return if expected?(env["vagrant.error"])
          destroy = env.dup
          destroy[:config_validate] = false
          destroy[:force_confirm_destroy] = true
          env[:action_runner].run(machine.provider.action(:destroy), destroy)
        end

        private

        def box_template(env, driver)
          box = env[:machine].box
          unless box
            raise Core::Error, "Name a template with `template` in the osmates provider block, or set " \
                               "config.vm.box to a box made for OSMates."
          end
          source = Core::Box.source(box.metadata, box.directory, name: box.name, version: box.version)
          return source.name if source.is_a?(Core::Box::Template)
          env[:machine].env.lock("osmates-box-#{source.template}", retry: true) { import(env, driver, source) }
          source.template
        end

        def import(env, driver, source)
          return if driver.templates.any? { |template| template["name"] == source.template }
          if driver.info(source.template)
            raise Core::Error, "OSMates has a machine named #{source.template} that is not a template. Delete it " \
                               "with `osmates vm delete #{source.template}` and run `vagrant up` again."
          end
          env[:ui].info("Importing the box's disk as the template #{source.template}. This takes a few minutes...")
          making(env, driver, source.template) do
            driver.import(source.path, name: source.template, user: source.user)
            driver.make_template(source.template)
          end
        end

        # The name was free before the command, so a machine that has it after a failure is this command's, unless
        # another process took the name meanwhile.
        def making(env, driver, name)
          yield
        rescue Exception => e
          raise if e.is_a?(Core::CommandFailed) && TAKEN.include?(e.code)
          begin
            driver.delete(name) if driver.info(name)
          rescue Core::Error => cleanup
            env[:ui].warn("#{name} stays in OSMates: #{cleanup.message}")
          end
          raise e
        end

        def expected?(error)
          return true if error.is_a?(Core::Error)
          defined?(::Vagrant::Errors::VagrantError) && error.is_a?(::Vagrant::Errors::VagrantError)
        end
      end
    end
  end
end

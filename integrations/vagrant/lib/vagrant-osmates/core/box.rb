require "pathname"
require_relative "errors"
require_relative "names"

module VagrantPlugins
  module OSMates
    module Core
      class BoxInvalid < Error; end

      # A box's metadata.json names a template in the library or carries a disk `osmates vm export` wrote.
      module Box
        Template = Struct.new(:name)
        Disk = Struct.new(:path, :user, :template)

        def self.source(metadata, directory, name:, version:)
          box = "The box #{name} (#{version})"
          template = metadata["template"]
          disk = metadata["disk"]
          if template && disk
            raise BoxInvalid, "#{box} names both a template and a disk. Keep one in its metadata.json."
          end
          return Template.new(template_name(text(template, "template", box), box)) if template
          return disk_source(text(disk, "disk", box), metadata, directory, name, version, box) if disk
          raise BoxInvalid, "#{box} names no template and no disk. Add one of them to its metadata.json."
        end

        def self.disk_source(disk, metadata, directory, name, version, box)
          relative = Pathname.new(disk)
          if relative.absolute? || relative.each_filename.include?("..")
            raise BoxInvalid, "#{box} names the disk #{disk}, which is not a file inside the box."
          end
          path = File.join(directory.to_s, relative.to_s)
          raise BoxInvalid, "#{box} names the disk #{disk}, which the box doesn't hold." unless File.file?(path)
          user = metadata["user"] && text(metadata["user"], "user", box)
          # A box added again under the same name and version is a new import, not the old template.
          fingerprint = Names.digest(File.expand_path(path), File.size(path), File.mtime(path).to_i)
          Disk.new(path, user, Names.box_template(name, version, fingerprint))
        end

        # `osmates vm clone` would read a name that starts with - as one of its options.
        def self.template_name(template, box)
          return template unless template.start_with?("-")
          raise BoxInvalid, "#{box} names the template #{template}, which starts with - and would read as an option."
        end

        def self.text(value, key, box)
          return value if value.is_a?(String) && !value.strip.empty?
          raise BoxInvalid, "#{box} has a \"#{key}\" in its metadata.json that is empty or not a string."
        end

        private_class_method :disk_source, :template_name, :text
      end
    end
  end
end

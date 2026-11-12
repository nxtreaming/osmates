module VagrantPlugins
  module OSMates
    module Core
      module Locator
        APP = "/Applications/OSMates.app/Contents/Helpers/osmates".freeze

        def self.find(search_path = ENV["PATH"], app: APP)
          search_path.to_s.split(File::PATH_SEPARATOR).each do |folder|
            next if folder.empty?
            candidate = File.join(File.expand_path(folder), "osmates")
            return candidate if File.file?(candidate) && File.executable?(candidate)
          end
          File.file?(app) && File.executable?(app) ? app : nil
        end
      end
    end
  end
end

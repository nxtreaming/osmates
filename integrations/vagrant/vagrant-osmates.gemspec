require_relative "lib/vagrant-osmates/version"

Gem::Specification.new do |spec|
  spec.name = "vagrant-osmates"
  spec.version = VagrantPlugins::OSMates::VERSION
  spec.summary = "A Vagrant provider for OSMates machines on Apple silicon Macs."
  spec.description = "Makes Vagrant machines as OSMates clones of a template or of a box's disk, and drives them " \
                     "with the osmates command line."
  spec.authors = ["TablePro"]
  spec.license = "MIT"
  spec.homepage = "https://osmates.com"
  spec.metadata = {
    "source_code_uri" => "https://github.com/osmates/osmates/tree/main/integrations/vagrant"
  }
  spec.required_ruby_version = ">= 2.6"
  spec.files = Dir.chdir(__dir__) { Dir["lib/**/*.rb"] + ["LICENSE", "README.md"] }
  spec.require_paths = ["lib"]
end

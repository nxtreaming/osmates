require "minitest/autorun"
require "fileutils"
require "json"
require "pathname"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "vagrant-osmates/core"
require "vagrant-osmates/action/create"
require "vagrant-osmates/action/configure"
require "vagrant-osmates/action/forward_ports"
require "vagrant-osmates/action/start"
require "vagrant-osmates/action/stop"
require "vagrant-osmates/action/snapshots"
require "vagrant-osmates/action/ssh"
require "vagrant-osmates/action/export_disk"

OSM = VagrantPlugins::OSMates

# The fake osmates of test/support, over a library in a temporary folder that each test starts from.
class FakeLibrary
  BIN = File.expand_path("support/fake_osmates", __dir__)

  attr_reader :dir

  def initialize(state = {})
    @dir = Dir.mktmpdir("vagrant-osmates-")
    @state_path = File.join(@dir, "state.json")
    @log_path = File.join(@dir, "calls.jsonl")
    File.write(@state_path, JSON.generate({ "machines" => {} }.merge(state)))
    File.write(@log_path, "")
    ENV["FAKE_OSMATES_STATE"] = @state_path
    ENV["FAKE_OSMATES_LOG"] = @log_path
  end

  def state
    JSON.parse(File.read(@state_path))
  end

  def update
    current = state
    yield current
    File.write(@state_path, JSON.generate(current))
  end

  def machine(name)
    state["machines"][name]
  end

  def add(name, attributes = {})
    machine = { "id" => "#{name.upcase}-ID", "name" => name, "state" => "stopped" }.merge(attributes)
    update { |current| current["machines"][name] = machine }
    machine
  end

  def fail(label, attributes)
    update { |current| (current["failures"] ||= {})[label] = attributes }
  end

  def calls
    File.readlines(@log_path).map { |line| JSON.parse(line)["argv"] }
  end

  def calls_of(*words)
    calls.select { |argv| argv.first(words.length) == words }
  end

  def forget_calls
    File.write(@log_path, "")
  end

  def cli(runner: OSM::Core::Runner.new)
    OSM::Core::CLI.new(BIN, runner: runner)
  end

  def driver(**options)
    OSM::Core::Driver.new(cli, sleeper: ->(_) {}, **options)
  end

  def close
    FileUtils.rm_rf(@dir)
    ENV.delete("FAKE_OSMATES_STATE")
    ENV.delete("FAKE_OSMATES_LOG")
  end
end

class FakeUI
  attr_reader :lines

  def initialize
    @lines = []
  end

  %i[info detail warn output error].each do |level|
    define_method(level) { |text, *_| @lines << [level, text] }
  end

  def text
    @lines.map(&:last).join("\n")
  end
end

class FakeProvider
  attr_reader :driver, :actions

  def initialize(driver)
    @driver = driver
    @actions = []
  end

  def action(name)
    @actions << name
    [:action, name]
  end

  def key_pair
    ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGFrZWtleWZha2VrZXlmYWtla2V5ZmFrZWtleWZha2U vagrant", "PRIVATE KEY\n"]
  end
end

class FakeEnvironment
  attr_reader :locks

  def initialize
    @locks = []
  end

  def lock(name, **options)
    @locks << [name, options]
    yield
  end
end

ProviderConfig = Struct.new(:name, :template, :snapshot, :cpus, :memory, :gui, :queue)
SSHConfig = Struct.new(:username, :private_key_path, :guest_port, :shell)
VMConfig = Struct.new(:networks, :communicator)
WinSSHConfig = Struct.new(:shell)
MachineConfig = Struct.new(:ssh, :vm, :winssh)
MachineState = Struct.new(:id)
FakeBox = Struct.new(:name, :version, :directory, :metadata)

class FakeMachine
  attr_accessor :id, :box
  attr_reader :name, :provider, :provider_config, :config, :data_dir, :env

  def initialize(driver, data_dir:, provider_config: ProviderConfig.new(nil, "base", nil, nil, nil, false, false),
                 networks: [], box: nil)
    @name = :default
    @provider = FakeProvider.new(driver)
    @provider_config = provider_config
    @config = MachineConfig.new(SSHConfig.new(nil, nil, 22, "bash -l"), VMConfig.new(networks, :ssh),
                                WinSSHConfig.new("cmd"))
    @data_dir = Pathname.new(data_dir)
    @box = box
    @env = FakeEnvironment.new
  end

  def state
    MachineState.new(id ? provider.driver.state(id) : :not_created)
  end
end

module ActionTest
  def run_action(middleware, env, *args)
    reached = false
    middleware.new(->(_) { reached = true }, env, *args).call(env)
    reached
  end

  def environment(machine, extra = {})
    { machine: machine, ui: FakeUI.new, root_path: Pathname.new("/Users/dat/Projects/Web App") }.merge(extra)
  end
end

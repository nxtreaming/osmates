require_relative "test_helper"

class ActionsTest < Minitest::Test
  include ActionTest

  SSH_FORWARD = [:forwarded_port, { guest: 22, host: 2222, host_ip: "127.0.0.1", id: "ssh", protocol: "tcp" }].freeze

  def setup
    @library = FakeLibrary.new
    @data = Dir.mktmpdir("vagrant-osmates-data-")
  end

  def teardown
    @library.close
    FileUtils.rm_rf(@data)
  end

  def machine(**options)
    FakeMachine.new(@library.driver, data_dir: @data, **options)
  end

  def config(**values)
    ProviderConfig.new(values[:name], values[:template], values[:snapshot], values[:cpus], values[:memory],
                       values.fetch(:gui, false), values.fetch(:queue, false))
  end

  def created(attributes = {})
    @library.add("web", { "state" => "stopped" }.merge(attributes))
    found = machine
    found.id = "WEB-ID"
    found
  end

  def test_create_clones_the_template_under_a_name_of_the_project
    @library.add("base", "template" => true)
    found = machine(provider_config: config(template: "base"))
    env = environment(found)
    assert run_action(OSM::Action::Create, env)
    clone = @library.calls_of("vm", "clone").first
    assert_equal %w[vm clone base], clone.first(3)
    assert_match(/\Aweb-app-default-[0-9a-f]{4}\z/, clone[3])
    assert_equal @library.machine(clone[3])["id"], found.id
    assert_match(/Cloning base as web-app-default-/, env[:ui].text)
  end

  def test_create_takes_the_name_and_snapshot_from_the_provider_block
    @library.add("base", "snapshots" => [{ "id" => "S", "name" => "clean" }])
    found = machine(provider_config: config(name: "api", template: "base", snapshot: "clean"))
    run_action(OSM::Action::Create, environment(found))
    assert_equal ["vm", "clone", "base", "api", "--snapshot", "clean", "--json"], @library.calls_of("vm", "clone").first
  end

  def test_create_refuses_a_name_another_machine_has
    @library.add("base")
    @library.add("api")
    found = machine(provider_config: config(name: "api", template: "base"))
    error = assert_raises(OSM::Core::Error) { run_action(OSM::Action::Create, environment(found)) }
    assert_match(/already has a machine named api/, error.message)
    assert_empty @library.calls_of("vm", "clone")
    refute_nil @library.machine("api")
  end

  def test_create_clones_the_template_a_box_names
    @library.add("debian-dev", "template" => true)
    metadata = { "provider" => "osmates", "template" => "debian-dev" }
    box = FakeBox.new("osmates/debian", "1.0", Pathname.new(@data), metadata)
    found = machine(provider_config: config, box: box)
    run_action(OSM::Action::Create, environment(found))
    assert_equal %w[vm clone debian-dev], @library.calls_of("vm", "clone").first.first(3)
  end

  def test_a_disk_box_is_imported_once_as_a_template
    box_dir = File.join(@data, "box")
    FileUtils.mkdir_p(box_dir)
    File.write(File.join(box_dir, "disk.qcow2"), "disk")
    box = FakeBox.new("osmates/debian", "1.0", Pathname.new(box_dir),
                      { "provider" => "osmates", "disk" => "disk.qcow2", "user" => "vagrant" })
    first = machine(provider_config: config, box: box)
    run_action(OSM::Action::Create, environment(first))
    second = machine(provider_config: config(name: "second"), box: box)
    run_action(OSM::Action::Create, environment(second))

    imports = @library.calls_of("vm", "import")
    assert_equal 1, imports.length
    template = imports.first[imports.first.index("--name") + 1]
    assert_equal ["--user", "vagrant"], imports.first[imports.first.index("--user"), 2]
    assert @library.machine(template)["template"]
    assert_equal [template, template], @library.calls_of("vm", "clone").map { |argv| argv[2] }
    assert_equal [["osmates-box-#{template}", { retry: true }]], first.env.locks
  end

  def test_a_failed_import_leaves_no_machine_behind
    box_dir = File.join(@data, "box")
    FileUtils.mkdir_p(box_dir)
    File.write(File.join(box_dir, "disk.img"), "disk")
    box = FakeBox.new("b", "0", Pathname.new(box_dir), { "disk" => "disk.img" })
    @library.fail("template make", "message" => "The disk is busy.")
    error = assert_raises(OSM::Core::CommandFailed) do
      run_action(OSM::Action::Create, environment(machine(provider_config: config, box: box)))
    end
    assert_match(/The disk is busy/, error.message)
    assert_empty @library.state["machines"]
    assert_equal 1, @library.calls_of("vm", "delete").length
  end

  def test_a_name_another_process_took_is_not_deleted
    @library.add("base")
    found = machine(provider_config: config(name: "api", template: "base"))
    driver = found.provider.driver
    library = @library
    driver.define_singleton_method(:clone) do |*_args, **_options|
      library.add("api")
      raise OSM::Core::CommandFailed.new(command: "osmates vm clone", status: 65, problem: "taken",
                                         code: "machineExists")
    end
    assert_raises(OSM::Core::CommandFailed) { run_action(OSM::Action::Create, environment(found)) }
    refute_nil @library.machine("api")
    assert_empty @library.calls_of("vm", "delete")
  end

  def test_a_clone_that_fails_after_it_was_made_is_deleted
    @library.add("base")
    found = machine(provider_config: config(name: "api", template: "base"))
    driver = found.provider.driver
    library = @library
    driver.define_singleton_method(:clone) do |*_args, **_options|
      library.add("api")
      raise Interrupt
    end
    assert_raises(Interrupt) { run_action(OSM::Action::Create, environment(found)) }
    assert_nil @library.machine("api")
    assert_nil found.id
  end

  def test_create_needs_a_template_or_a_box
    env = environment(machine(provider_config: config))
    error = assert_raises(OSM::Core::Error) { run_action(OSM::Action::Create, env) }
    assert_match(/Name a template with `template`/, error.message)
  end

  def test_an_unexpected_failure_later_in_up_destroys_the_new_machine
    found = created
    runs = []
    runner = Object.new
    runner.define_singleton_method(:run) { |callable, env| runs << [callable, env[:force_confirm_destroy]] }
    env = environment(found, destroy_on_error: true, action_runner: runner, "vagrant.error" => RuntimeError.new("bug"))
    OSM::Action::Create.new(->(_) {}, env).recover(env)
    assert_equal [[[:action, :destroy], true]], runs
    env["vagrant.error"] = OSM::Core::Error.new("expected")
    OSM::Action::Create.new(->(_) {}, env).recover(env)
    assert_equal 1, runs.length
  end

  def test_configure_changes_only_what_differs
    found = created("cpus" => 4, "memory" => 4 << 30)
    found.provider_config.cpus = 4
    found.provider_config.memory = 8192
    assert run_action(OSM::Action::Configure, environment(found))
    assert_equal [["vm", "set", "WEB-ID", "--memory", "8192M", "--json"]], @library.calls_of("vm", "set")
    @library.forget_calls
    run_action(OSM::Action::Configure, environment(found))
    assert_empty @library.calls_of("vm", "set")
  end

  def test_forward_ports_makes_the_machines_forwards_vagrants
    found = created("forwards" => [{ "transport" => "tcp", "hostPort" => 8080, "guest" => "localhost",
                                     "guestPort" => 80 }])
    found.config.vm.networks = [SSH_FORWARD]
    assert run_action(OSM::Action::ForwardPorts, environment(found))
    assert_equal [["vm", "set", "WEB-ID", "--unforward", "8080", "--forward", "2222:22", "--json"]],
                 @library.calls_of("vm", "set")
  end

  def test_port_collisions_count_the_ports_of_other_machines
    found = created("forwards" => [{ "transport" => "tcp", "hostPort" => 2222, "guest" => "localhost",
                                     "guestPort" => 22 }])
    @library.add("other", "forwards" => [{ "transport" => "tcp", "hostPort" => 2200, "guest" => "localhost",
                                            "guestPort" => 22 }])
    env = environment(found)
    run_action(OSM::Action::PreparePortCollisions, env)
    assert_equal [2200], env[:port_collision_extra_in_use].keys
  end

  def test_start_waits_for_the_agent
    found = created
    found.provider_config.queue = true
    env = environment(found)
    assert run_action(OSM::Action::Start, env)
    assert_equal ["vm", "start", "WEB-ID", "--wait", "agent", "--no-window", "--queue"],
                 @library.calls_of("vm", "start").first
    assert_match(/Starting the machine/, env[:ui].text)
  end

  def test_start_resumes_a_suspended_machine
    found = created("state" => "suspended")
    env = environment(found)
    run_action(OSM::Action::Start, env)
    assert_match(/Resuming the machine/, env[:ui].text)
    assert_equal :running, found.state.id
  end

  def test_resume_goes_on_with_a_paused_machine
    found = created("state" => "paused")
    run_action(OSM::Action::Resume, environment(found))
    assert_equal [%w[vm resume WEB-ID]], @library.calls_of("vm", "resume")
  end

  def test_grant_key_makes_a_key_and_authorizes_it_as_the_account
    found = created("state" => "running", "user" => "dat")
    assert run_action(OSM::Action::GrantKey, environment(found))
    private_key = File.join(@data, "private_key")
    assert_equal "PRIVATE KEY\n", File.read(private_key)
    assert_equal 0o600, File.stat(private_key).mode & 0o777
    exec = @library.calls_of("vm", "exec").first
    assert_equal ["vm", "exec", "WEB-ID", "--user", "dat", "--json", "--", "/bin/sh", "-c"], exec.first(9)
    assert_equal found.provider.key_pair.first, exec.last
    run_action(OSM::Action::GrantKey, environment(found))
    assert_equal 2, @library.calls_of("vm", "exec").length
    assert_equal found.provider.key_pair.first, @library.calls_of("vm", "exec").last.last
  end

  def test_grant_key_follows_the_vagrantfiles_user_and_windows
    found = created("state" => "running", "os" => "windows")
    found.config.ssh.username = "admin"
    run_action(OSM::Action::GrantKey, environment(found))
    exec = @library.calls_of("vm", "exec").first
    refute_includes exec, "--user"
    assert_includes exec, 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
  end

  def test_grant_key_says_what_the_guest_said
    found = created("state" => "running")
    @library.update { |state| state["exec"] = { "exitCode" => 1, "stderr" => "mkdir: Permission denied\n" } }
    error = assert_raises(OSM::Core::Error) { run_action(OSM::Action::GrantKey, environment(found)) }
    assert_equal "The guest agent could not authorize Vagrant's key for dat: mkdir: Permission denied", error.message
  end

  def test_grant_key_leaves_a_key_the_vagrantfile_names
    found = created("state" => "running")
    found.config.ssh.private_key_path = ["/Users/dat/.ssh/box_key"]
    assert run_action(OSM::Action::GrantKey, environment(found))
    assert_empty @library.calls_of("vm", "exec")
    refute File.exist?(File.join(@data, "private_key"))
  end

  def test_halt_shuts_down_and_waits
    found = created("state" => "running")
    @library.update { |state| state["stopping_infos"] = 2 }
    env = environment(found)
    assert run_action(OSM::Action::Stop, env)
    assert_equal [%w[vm stop WEB-ID]], @library.calls_of("vm", "stop")
    assert_equal :stopped, found.state.id
    assert_match(/Shutting the machine down/, env[:ui].text)
  end

  def test_halt_force_turns_off_and_a_suspended_machine_discards_its_memory
    found = created("state" => "running")
    run_action(OSM::Action::Stop, environment(found, force_halt: true))
    @library.update { |state| state["machines"]["web"]["state"] = "suspended" }
    run_action(OSM::Action::Stop, environment(found))
    assert_equal [%w[vm stop WEB-ID --force], %w[vm stop WEB-ID --discard]], @library.calls_of("vm", "stop")
  end

  def test_halt_leaves_a_stopped_machine
    found = created
    assert run_action(OSM::Action::Stop, environment(found))
    assert_empty @library.calls_of("vm", "stop")
  end

  def test_suspend_saves_the_memory
    found = created("state" => "running")
    run_action(OSM::Action::Suspend, environment(found))
    assert_equal :suspended, found.state.id
  end

  def test_destroy_turns_off_and_deletes
    found = created("state" => "running")
    assert run_action(OSM::Action::Destroy, environment(found, force_halt: true))
    assert_equal [%w[vm stop WEB-ID --force --discard]], @library.calls_of("vm", "stop")
    assert_equal [%w[vm delete WEB-ID]], @library.calls_of("vm", "delete")
    assert_nil @library.machine("web")
    assert_nil found.id
  end

  def test_destroy_graceful_shuts_down_first
    found = created("state" => "running")
    run_action(OSM::Action::Destroy, environment(found, force_halt: false))
    assert_equal [%w[vm stop WEB-ID --discard]], @library.calls_of("vm", "stop")
    assert_nil @library.machine("web")
  end

  def test_destroy_deletes_a_failed_machine_without_stopping_it
    found = created("state" => "failed")
    run_action(OSM::Action::Destroy, environment(found))
    assert_empty @library.calls_of("vm", "stop")
    assert_nil @library.machine("web")
    assert_nil found.id
  end

  def test_destroy_warns_about_a_failed_stop_and_still_deletes
    found = created("state" => "stopping")
    @library.fail("vm stop", "message" => "The worker doesn't answer.")
    env = environment(found)
    run_action(OSM::Action::Destroy, env)
    assert_match(/The machine did not stop: .*The worker doesn't answer/, env[:ui].text)
    assert_equal 2, @library.calls_of("vm", "stop").length
    assert_nil @library.machine("web")
  end

  def test_destroy_deletes_on_control_c
    found = created("state" => "running")
    driver = found.provider.driver
    stop = driver.method(:stop)
    stops = 0
    driver.define_singleton_method(:stop) do |*args, **options|
      stops += 1
      raise Interrupt if stops == 1
      stop.call(*args, **options)
    end
    assert_raises(Interrupt) { run_action(OSM::Action::Destroy, environment(found)) }
    assert_equal [%w[vm stop WEB-ID --force --discard]], @library.calls_of("vm", "stop")
    assert_equal [%w[vm delete WEB-ID]], @library.calls_of("vm", "delete")
    assert_nil @library.machine("web")
    assert_nil found.id
  end

  def test_destroy_of_a_machine_already_gone_succeeds
    found = machine
    found.id = "GONE"
    assert run_action(OSM::Action::Destroy, environment(found))
    assert_nil found.id
  end

  def test_a_failed_delete_keeps_the_machine
    found = created("state" => "running")
    @library.fail("vm delete", "message" => "The bundle is locked.")
    assert_raises(OSM::Core::CommandFailed) { run_action(OSM::Action::Destroy, environment(found)) }
    assert_equal "WEB-ID", found.id
  end

  def test_snapshots_save_restore_and_delete_by_name
    found = created
    run_action(OSM::Action::SnapshotSave, environment(found, snapshot_name: "clean"))
    id = @library.machine("web")["snapshots"].first["id"]
    run_action(OSM::Action::SnapshotRestore, environment(found, snapshot_name: "clean"))
    assert_equal id, @library.machine("web")["reverted_to"]
    run_action(OSM::Action::SnapshotDelete, environment(found, snapshot_name: "clean"))
    assert_empty @library.machine("web")["snapshots"]
    assert_equal [["snapshot", "create", "WEB-ID", "--name", "clean", "--json"], ["snapshot", "revert", "WEB-ID", id],
                  ["snapshot", "delete", "WEB-ID", id]],
                 @library.calls.reject { |argv| argv[1] == "list" }
  end

  def test_restoring_a_missing_snapshot_says_so
    found = created
    env = environment(found, snapshot_name: "nope")
    error = assert_raises(OSM::Core::Error) { run_action(OSM::Action::SnapshotRestore, env) }
    assert_equal "The machine has no snapshot named nope.", error.message
  end

  def test_vagrant_ssh_replaces_itself_with_osmates_ssh
    replaced = []
    runner = OSM::Core::Runner.new
    runner.define_singleton_method(:replace) { |argv| replaced << argv }
    found = FakeMachine.new(OSM::Core::Driver.new(@library.cli(runner: runner)), data_dir: @data)
    found.id = "WEB-ID"
    found.config.ssh.username = "root"
    OSM::Action::SSHShell.new(nil, {}).call(environment(found, ssh_opts: { extra_args: ["-A"] }))
    assert_equal [[FakeLibrary::BIN, "ssh", "WEB-ID", "--user", "root", "--", "-A"]], replaced
    OSM::Action::SSHShell.new(nil, {}).call(environment(found, ssh_opts: { plain_mode: true }))
    assert_equal [FakeLibrary::BIN, "ssh", "WEB-ID"], replaced.last
  end

  def test_vagrant_ssh_c_returns_the_commands_status
    found = created("state" => "running")
    @library.update { |state| state["ssh_status"] = 4 }
    env = environment(found, ssh_run_command: "exit 4", tty: false)
    assert run_action(OSM::Action::SSHCommand, env)
    assert_equal 4, env[:ssh_run_exit_status]
    assert_equal ["ssh", "WEB-ID", "--", "bash -l -c 'exit 4'"], @library.calls_of("ssh").first
  end

  def test_package_exports_the_disk_and_names_it
    found = created("user" => "vagrant")
    folder = File.join(@data, "package")
    FileUtils.mkdir_p(folder)
    assert run_action(OSM::Action::ExportDisk, environment(found, "export.temp_dir" => folder))
    assert File.file?(File.join(folder, "disk.qcow2"))
    assert_equal({ "provider" => "osmates", "architecture" => "arm64", "disk" => "disk.qcow2", "user" => "vagrant" },
                 JSON.parse(File.read(File.join(folder, "metadata.json"))))
    metadata = JSON.parse(File.read(File.join(folder, "metadata.json")))
    disk = OSM::Core::Box.source(metadata, folder, name: "packaged", version: "0")
    assert_equal File.join(folder, "disk.qcow2"), disk.path
  end

  def test_package_refuses_macos
    found = created("os" => "macOS")
    error = assert_raises(OSM::Core::Error) do
      run_action(OSM::Action::ExportDisk, environment(found, "export.temp_dir" => @data))
    end
    assert_match(/doesn't start from its disk alone/, error.message)
    assert_empty @library.calls_of("vm", "export")
  end
end

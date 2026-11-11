require_relative "test_helper"

class DriverTest < Minitest::Test
  def setup
    @library = FakeLibrary.new
    @driver = @library.driver
  end

  def teardown
    @library.close
  end

  def test_a_missing_machine_is_not_created
    assert_nil @driver.info("missing")
    assert_equal :not_created, @driver.state("missing")
  end

  def test_other_failures_are_not_taken_for_a_missing_machine
    @library.fail("vm info", "message" => "osmatesd doesn't answer.", "code" => "serviceUnreachable")
    error = assert_raises(OSM::Core::CommandFailed) { @driver.state("dev") }
    assert_equal "serviceUnreachable", error.code
  end

  def test_states_are_symbols_and_new_ones_are_unknown
    @library.add("dev", "state" => "suspended")
    @library.add("odd", "state" => "hibernating")
    assert_equal :suspended, @driver.state("dev")
    assert_equal :suspended, @driver.state("DEV-ID")
    assert_equal :unknown, @driver.state("odd")
  end

  def test_clone_names_the_snapshot
    @library.add("base", "template" => true, "snapshots" => [{ "id" => "S1", "name" => "clean" }])
    made = @driver.clone("base", "web", snapshot: "clean")
    assert_equal ["vm", "clone", "base", "web", "--snapshot", "clean", "--json"], @library.calls.last
    assert_equal "web", made["name"]
    assert_equal made["id"], @library.machine("web")["id"]
  end

  def test_import_asks_for_a_new_identity_and_the_account
    disk = File.join(@library.dir, "disk.qcow2")
    File.write(disk, "disk")
    @driver.import(disk, name: "vagrant-box", user: "vagrant")
    assert_equal ["vm", "import", disk, "--name", "vagrant-box", "--new-identity", "--user", "vagrant", "--json"],
                 @library.calls.last
  end

  def test_forwards_go_in_one_call_and_none_means_no_call
    @library.add("dev")
    assert_nil @driver.change_forwards("dev", remove: [], add: [])
    @driver.change_forwards("dev", remove: ["8080", "15353/udp"], add: ["2222:22", "9000:[::1]:9000"])
    assert_equal ["vm", "set", "dev", "--unforward", "8080", "--unforward", "15353/udp", "--forward", "2222:22",
                  "--forward", "9000:[::1]:9000", "--json"], @library.calls.last
    assert_equal [2222, 9000], @library.machine("dev")["forwards"].map { |forward| forward["hostPort"] }
  end

  def test_a_share_carries_its_flags
    @library.add("dev")
    @driver.share("dev", "vagrant", "/Users/dat/web", read_only: true, events: false)
    assert_equal ["vm", "set", "dev", "--share", "vagrant=/Users/dat/web", "--read-only", "--no-events", "--json"],
                 @library.calls.last
    @driver.share("dev", "data", "/Users/dat/data")
    assert_equal ["vm", "set", "dev", "--share", "data=/Users/dat/data", "--json"], @library.calls.last
  end

  def test_start_waits_for_the_agent_without_a_window_unless_asked
    @library.add("dev")
    @driver.start("dev")
    assert_equal ["vm", "start", "dev", "--wait", "agent", "--no-window"], @library.calls.last
    @library.update { |state| state["machines"]["dev"]["state"] = "stopped" }
    @driver.start("dev", window: true, queue: true)
    assert_equal ["vm", "start", "dev", "--wait", "agent", "--queue"], @library.calls.last
    assert_equal :running, @driver.state("dev")
  end

  def test_stop_passes_force_and_discard
    @library.add("dev", "state" => "running")
    @driver.stop("dev", force: true, discard: true)
    assert_equal ["vm", "stop", "dev", "--force", "--discard"], @library.calls.last
  end

  def test_wait_for_polls_until_the_state_comes
    @library.add("dev", "state" => "running")
    @library.update { |state| state["stopping_infos"] = 3 }
    @driver.stop("dev")
    info = @driver.wait_for("dev", timeout: 60) { |found| OSM::Core::Driver.state_of(found) == :stopped }
    assert_equal "stopped", info.dig("status", "state")
    assert_equal 3, @library.calls_of("vm", "info").length
  end

  def test_wait_for_gives_up_at_its_limit
    @library.add("dev", "state" => "running")
    now = 0
    driver = OSM::Core::Driver.new(@library.cli, sleeper: ->(seconds) { now += seconds }, clock: -> { now })
    assert_raises(OSM::Core::TimedOut) { driver.wait_for("dev", timeout: 5) { false } }
    assert_equal 6, @library.calls_of("vm", "info").length
  end

  def test_the_newest_snapshot_of_a_name_wins
    @library.add("dev", "snapshots" => [
                   { "id" => "OLD", "name" => "clean", "createdAt" => "2026-11-01T10:00:00Z" },
                   { "id" => "NEW", "name" => "clean", "createdAt" => "2026-11-02T10:00:00Z" },
                   { "id" => "OTHER", "name" => "other", "createdAt" => "2026-11-03T10:00:00Z" }
                 ])
    assert_equal "NEW", @driver.snapshot_named("dev", "clean")["id"]
    assert_nil @driver.snapshot_named("dev", "missing")
    assert_equal %w[clean clean other], @driver.snapshots("dev").map { |record| record["name"] }
  end

  def test_exec_decodes_the_programs_output
    @library.add("dev", "state" => "running")
    @library.update { |state| state["exec"] = { "exitCode" => 2, "stdout" => "out", "stderr" => "bad key" } }
    result = @driver.exec("dev", ["/bin/sh", "-c", "exit 2"], user: "dat")
    assert_equal ["vm", "exec", "dev", "--user", "dat", "--json", "--", "/bin/sh", "-c", "exit 2"], @library.calls.last
    assert_equal 2, result.exit_code
    assert_equal "out", result.stdout
    assert_equal "bad key", result.stderr
    refute result.timed_out
  end

  def test_export_writes_qcow2_by_default
    @library.add("dev")
    file = File.join(@library.dir, "disk.qcow2")
    @driver.export("dev", file)
    assert_equal ["vm", "export", "dev", file, "--format", "qcow2", "--json"], @library.calls.last
    assert File.file?(file)
  end
end

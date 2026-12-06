require_relative "test_helper"

class CLITest < Minitest::Test
  def setup
    @library = FakeLibrary.new
  end

  def teardown
    @library.close
  end

  def test_json_parses_standard_output
    @library.add("base")
    info = @library.cli.json("vm", "info", "base")
    assert_equal "base", info.dig("status", "name")
    assert_equal [["vm", "info", "base", "--json"]], @library.calls
  end

  def test_json_goes_before_the_program
    @library.add("base", "state" => "running")
    @library.cli.json("vm", "exec", "base", "--", "uname", "--json")
    assert_equal ["vm", "exec", "base", "--json", "--", "uname", "--json"], @library.calls.last
  end

  def test_a_failure_with_json_reads_the_error_object
    error = assert_raises(OSM::Core::CommandFailed) { @library.cli.json("vm", "info", "missing") }
    assert_equal "noSuchMachine", error.code
    assert_equal "failed", error.kind
    assert_equal 1, error.status
    assert_equal "No machine is named missing.", error.problem
    assert_equal "`osmates vm info` failed: No machine is named missing.\nSteps that may fix it:\n" \
                 "  List the machines: osmates vm list", error.message
  end

  def test_a_destructive_step_says_so
    error = OSM::Core::CommandFailed.new(
      command: "osmates vm start", status: 1, problem: "The saved memory is from another Mac.",
      actions: [{ "purpose" => "Discard it", "command" => "osmates vm stop dev --discard", "destructive" => true },
                { "purpose" => "Read about it", "url" => "https://osmates.com/docs", "destructive" => false },
                { "purpose" => "Nothing to run", "destructive" => false }])
    assert_includes error.message, "  Discard it: osmates vm stop dev --discard (destructive)"
    assert_includes error.message, "  Read about it: https://osmates.com/docs"
    refute_includes error.message, "Nothing to run"
  end

  def test_a_failure_without_json_keeps_the_text
    @library.add("base")
    @library.fail(
      "vm start", "message" => "Apple Virtualization runs at most two macOS machines at once.", "status" => 75
    )
    error = assert_raises(OSM::Core::CommandFailed) { @library.cli.run("vm", "start", "base") }
    assert_equal 75, error.status
    assert error.temporary?
    assert_nil error.code
    assert_equal "Error: Apple Virtualization runs at most two macOS machines at once.", error.problem
  end

  def test_output_that_is_not_json_is_a_failure
    script = File.join(@library.dir, "prints-text")
    File.write(script, "#!/bin/sh\necho hello\n")
    File.chmod(0o755, script)
    error = assert_raises(OSM::Core::CommandFailed) { OSM::Core::CLI.new(script).json("status") }
    assert_match(/its output is not JSON/, error.message)
  end

  def test_a_missing_command_says_how_to_add_it
    cli = OSM::Core::CLI.new(File.join(@library.dir, "nothing-here"))
    error = assert_raises(OSM::Core::CommandFailed) { cli.json("vm", "list") }
    assert_equal 127, error.status
    assert_match(/Turn on osmates in Terminal in OSMates > Settings… > Command Line/, error.message)
    assert_raises(OSM::Core::CommandFailed) { cli.attached("ssh", "dev") }
  end

  def test_attached_returns_the_exit_status
    @library.add("dev", "state" => "running")
    @library.update { |state| state["ssh_status"] = 3 }
    assert_equal 3, @library.cli.attached("ssh", "dev", "--", "false")
  end

  def test_the_locator_takes_the_path_first_then_the_app
    folder = File.join(@library.dir, "bin")
    FileUtils.mkdir_p(folder)
    app = File.join(@library.dir, "osmates-in-app")
    File.write(app, "")
    File.chmod(0o755, app)
    assert_equal app, OSM::Core::Locator.find(folder, app: app)
    FileUtils.cp(app, File.join(folder, "osmates"))
    assert_equal File.join(folder, "osmates"), OSM::Core::Locator.find("/nowhere:#{folder}", app: app)
    assert_nil OSM::Core::Locator.find("", app: File.join(@library.dir, "missing"))
  end
end

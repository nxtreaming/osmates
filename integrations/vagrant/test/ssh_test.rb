require_relative "test_helper"

class SSHTest < Minitest::Test
  def running(state: "listening", guest_port: 22, guest: "localhost", machine: "running")
    {
      "status" => { "state" => machine },
      "configuration" => { "account" => { "user" => "dat" } },
      "forwards" => [
        { "forward" => { "hostPort" => 8080, "guestPort" => 80, "guest" => "localhost", "transport" => "tcp" },
          "state" => "listening" },
        { "forward" => { "hostPort" => 2200, "guestPort" => guest_port, "guest" => guest, "transport" => "tcp" },
          "state" => state }
      ]
    }
  end

  def test_vagrants_ssh_uses_the_forward_of_its_port
    assert_equal({ host: "127.0.0.1", port: 2200, username: "dat" }, OSM::Core::SSH.info(running, guest_port: 22))
  end

  def test_no_ssh_until_the_forward_listens
    assert_nil OSM::Core::SSH.info(running(machine: "starting"), guest_port: 22)
    assert_nil OSM::Core::SSH.info(running(state: { "unavailable" => { "reason" => "in use" } }), guest_port: 22)
    assert_nil OSM::Core::SSH.info(running(guest_port: 2022), guest_port: 22)
    assert_nil OSM::Core::SSH.info(running(guest: "192.168.64.3"), guest_port: 22)
    assert_nil OSM::Core::SSH.info(nil, guest_port: 22)
  end

  def test_vagrant_ssh_runs_osmates_ssh
    assert_equal %w[ssh ID], OSM::Core::SSH.shell("ID")
    assert_equal ["ssh", "ID", "--user", "root", "--", "-L", "8080:localhost:80"],
                 OSM::Core::SSH.shell("ID", user: "root", extra_args: ["-L", "8080:localhost:80"])
  end

  def test_a_command_is_wrapped_in_the_shell
    args = OSM::Core::SSH.command("ID", command: "echo 'it''s' $HOME", shell: "bash -l", tty: true)
    assert_equal ["ssh", "ID", "--", "-t", "bash -l -c 'echo '\\''it'\\'''\\''s'\\'' $HOME'"], args
    args = OSM::Core::SSH.command("ID", command: "true", shell: "sh", extra_args: ["-T"], tty: true)
    assert_equal ["ssh", "ID", "--", "-T", "sh -c 'true'"], args
  end

  def test_the_quoting_survives_a_shell
    remote = OSM::Core::SSH.remote("printf '%s' \"a b\" 'c'\"'\"'d'", "sh")
    output = IO.popen(["/bin/sh", "-c", remote], &:read)
    assert_equal "a bc'd", output
  end

  def test_windows_shells_get_their_own_form
    assert_equal "cmd /C dir ", OSM::Core::SSH.remote("dir", "cmd")
    remote = OSM::Core::SSH.remote("Get-Date", "powershell")
    encoded = remote.split(" ").last
    assert_equal "$ProgressPreference = \"SilentlyContinue\"; Get-Date",
                 Base64.decode64(encoded).force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8)
  end
end

require_relative "test_helper"
require "base64"

class KeyGrantTest < Minitest::Test
  KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGFrZWtleWZha2VrZXlmYWtla2V5ZmFrZWtleWZha2U vagrant".freeze

  def setup
    @home = Dir.mktmpdir("vagrant-osmates-home-")
  end

  def teardown
    FileUtils.rm_rf(@home)
  end

  def test_the_posix_script_adds_the_key_once_with_sshs_modes
    program = OSM::Core::KeyGrant.program("linux", KEY)
    assert_equal ["/bin/sh", "-c", OSM::Core::KeyGrant::POSIX, "sh", KEY], program
    2.times { assert system({ "HOME" => @home }, *program) }
    file = File.join(@home, ".ssh", "authorized_keys")
    assert_equal "#{KEY}\n", File.read(file)
    assert_equal 0o600, File.stat(file).mode & 0o777
    assert_equal 0o700, File.stat(File.dirname(file)).mode & 0o777
  end

  def test_the_posix_script_keeps_the_keys_already_there
    FileUtils.mkdir_p(File.join(@home, ".ssh"))
    File.write(File.join(@home, ".ssh", "authorized_keys"), "ssh-ed25519 AAAAother person\n")
    assert system({ "HOME" => @home }, *OSM::Core::KeyGrant.program("macOS", KEY))
    assert_equal "ssh-ed25519 AAAAother person\n#{KEY}\n", File.read(File.join(@home, ".ssh", "authorized_keys"))
  end

  def test_windows_writes_the_administrators_file
    program = OSM::Core::KeyGrant.program("windows", KEY)
    assert_equal ['C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe', "-NoProfile", "-NonInteractive",
                  "-EncodedCommand"], program.first(4)
    script = Base64.decode64(program.last).force_encoding(Encoding::UTF_16LE).encode(Encoding::UTF_8)
    assert script.start_with?("$key = '#{KEY}'\n")
    assert_includes script, "administrators_authorized_keys"
    assert_includes script, "/inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F'"
    refute OSM::Core::KeyGrant.as_account?("windows")
    assert OSM::Core::KeyGrant.as_account?("linux")
  end

  def test_only_one_line_of_a_key_goes_in
    ["#{KEY}\nssh-rsa AAAA evil", "ssh-ed25519 AAAA'; Remove-Item C:\\ -Recurse; '", "", "not a key"].each do |key|
      assert_raises(OSM::Core::Error) { OSM::Core::KeyGrant.program("windows", key) }
    end
  end
end

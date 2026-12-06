require_relative "test_helper"

class BoxTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("vagrant-osmates-box-")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def source(metadata, name: "osmates/debian", version: "1.0.0")
    OSM::Core::Box.source(metadata, Pathname.new(@dir), name: name, version: version)
  end

  def test_a_box_names_a_template
    found = source({ "provider" => "osmates", "template" => "debian-dev" })
    assert_equal OSM::Core::Box::Template.new("debian-dev"), found
  end

  def test_a_box_carries_a_disk
    File.write(File.join(@dir, "disk.qcow2"), "disk")
    found = source({ "provider" => "osmates", "disk" => "disk.qcow2", "user" => "vagrant" })
    assert_equal File.join(@dir, "disk.qcow2"), found.path
    assert_equal "vagrant", found.user
    assert_match(/\Avagrant-osmates-debian-1-0-0-[0-9a-f]{8}\z/, found.template)
    assert OSM::Core::Names.machine?(found.template)
  end

  def test_a_disk_box_added_again_is_another_template
    disk = File.join(@dir, "disk.qcow2")
    File.write(disk, "disk")
    first = source({ "provider" => "osmates", "disk" => "disk.qcow2" }).template
    File.utime(Time.now, Time.now + 60, disk)
    refute_equal first, source({ "provider" => "osmates", "disk" => "disk.qcow2" }).template
  end

  def test_a_long_box_name_still_makes_a_machine_name
    File.write(File.join(@dir, "disk.img"), "disk")
    long = "organisation/#{"very-long-box-name-" * 5}"
    found = source({ "disk" => "disk.img" }, name: long, version: "2026.11.11")
    assert_operator found.template.length, :<=, 63
    assert OSM::Core::Names.machine?(found.template)
  end

  def test_a_box_names_one_source
    error = assert_raises(OSM::Core::BoxInvalid) { source({ "template" => "a", "disk" => "b" }) }
    assert_match(/names both a template and a disk/, error.message)
    error = assert_raises(OSM::Core::BoxInvalid) { source({ "provider" => "osmates" }) }
    assert_match(/names no template and no disk/, error.message)
    error = assert_raises(OSM::Core::BoxInvalid) { source({ "template" => " " }) }
    assert_match(/"template" in its metadata.json that is empty/, error.message)
  end

  def test_a_template_name_is_never_an_option
    error = assert_raises(OSM::Core::BoxInvalid) { source({ "template" => "--ephemeral" }) }
    assert_match(/names the template --ephemeral, which starts with -/, error.message)
    assert_equal "debian-dev", source({ "template" => "debian-dev" }).name
  end

  def test_the_disk_stays_inside_the_box
    %w[../outside.img /etc/hosts].each do |disk|
      error = assert_raises(OSM::Core::BoxInvalid) { source({ "disk" => disk }) }
      assert_match(/not a file inside the box/, error.message)
    end
    error = assert_raises(OSM::Core::BoxInvalid) { source({ "disk" => "missing.img" }) }
    assert_match(/which the box doesn't hold/, error.message)
  end

  def test_the_example_box_names_a_template
    metadata = JSON.parse(File.read(File.expand_path("../example_box/metadata.json", __dir__)))
    assert_equal "osmates", metadata["provider"]
    assert_equal OSM::Core::Box::Template.new("debian-dev"), source(metadata)
  end
end

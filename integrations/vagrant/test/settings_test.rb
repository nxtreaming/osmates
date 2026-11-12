require_relative "test_helper"

class SettingsTest < Minitest::Test
  def test_the_defaults_are_valid
    assert_empty OSM::Core::Settings.errors
    assert_empty OSM::Core::Settings.errors(name: "web", template: "base", snapshot: "clean", cpus: 4, memory: 4096)
    assert_empty OSM::Core::Settings.errors(memory: "8G", gui: true, queue: true)
  end

  def test_wrong_values_are_named
    errors = OSM::Core::Settings.errors(name: "Web", template: "", snapshot: 3, cpus: 0, memory: "lots", gui: "yes",
                                        queue: nil)
    assert_equal 7, errors.length
    assert_match(/\Aname must be 1 to 63/, errors[0])
    assert_match(/\Amemory must be megabytes/, errors[4])
  end

  def test_memory_is_megabytes_or_a_size
    assert_equal "4096M", OSM::Core::Settings.memory(4096)
    assert_equal "8G", OSM::Core::Settings.memory("8g")
    assert_nil OSM::Core::Settings.memory(-1)
    assert_nil OSM::Core::Settings.memory("4 GB")
    assert_equal 4 << 30, OSM::Core::Settings.memory_bytes("4G")
    assert_equal 512 << 20, OSM::Core::Settings.memory_bytes("512M")
  end
end

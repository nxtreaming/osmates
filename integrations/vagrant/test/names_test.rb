require_relative "test_helper"

class NamesTest < Minitest::Test
  def test_a_machine_name_comes_from_the_project_and_the_machine
    assert_equal "web-app-default-1a2b", OSM::Core::Names.machine("Web App", "default", suffix: "1a2b")
    assert_equal "vagrant-1a2b", OSM::Core::Names.machine("___", "", suffix: "1a2b")
    long = OSM::Core::Names.machine("p" * 80, "default", suffix: "1a2b")
    assert_equal 63, long.length
    assert long.end_with?("-1a2b")
    assert OSM::Core::Names.machine?(OSM::Core::Names.machine("Ünïcode -- Project", "db"))
  end

  def test_machine_names_follow_osmates
    assert OSM::Core::Names.machine?("dev")
    assert OSM::Core::Names.machine?("a" * 63)
    refute OSM::Core::Names.machine?("a" * 64)
    refute OSM::Core::Names.machine?("-dev")
    refute OSM::Core::Names.machine?("dev-")
    refute OSM::Core::Names.machine?("Dev")
    refute OSM::Core::Names.machine?("")
  end

  def test_a_share_name_comes_from_the_guest_path
    assert_equal "vagrant", OSM::Core::Names.share("/vagrant")
    assert_equal "home-dat-src", OSM::Core::Names.share("/home/dat/src/")
    assert_equal "C-vagrant", OSM::Core::Names.share("C:\\vagrant")
    assert_equal "srv-my app", OSM::Core::Names.share("/srv/my app")
    assert_equal "root", OSM::Core::Names.share("/")
    assert_equal "vagrant-con", OSM::Core::Names.share("/con")
    long = OSM::Core::Names.share("/#{"folder/" * 20}")
    assert_operator long.length, :<=, 64
    assert_match(/-[0-9a-f]{8}\z/, long)
  end
end

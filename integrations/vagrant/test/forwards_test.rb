require_relative "test_helper"

class ForwardsTest < Minitest::Test
  SSH = [:forwarded_port, { guest: 22, host: 2222, host_ip: "127.0.0.1", id: "ssh", auto_correct: true,
                            protocol: "tcp" }].freeze

  def test_vagrants_forwards_become_osmates_specs
    networks = [
      SSH,
      [:forwarded_port, { guest: 53, host: 15353, protocol: "udp" }],
      [:forwarded_port, { guest: 9000, host: 9000, guest_ip: "::1", protocol: "tcp" }],
      [:forwarded_port, { guest: 80, host: 8080, host_ip: "localhost", disabled: true }],
      [:private_network, { ip: "192.168.56.10" }]
    ]
    wanted = OSM::Core::Forwards.wanted(networks)
    assert_equal ["2222:22", "15353:53/udp", "9000:[::1]:9000"], wanted.map(&:spec)
    assert_equal ["2222", "15353/udp", "9000"], wanted.map(&:key)
  end

  def test_a_forward_listens_on_the_loopback_only
    error = assert_raises(OSM::Core::ForwardInvalid) do
      OSM::Core::Forwards.wanted([[:forwarded_port, { guest: 80, host: 8080, host_ip: "0.0.0.0" }]])
    end
    assert_match(/listen on 127.0.0.1 and ::1 only/, error.message)
  end

  def test_the_plan_removes_ports_that_went_and_adds_what_changed
    current = [
      OSM::Core::Forwards::Forward.new("tcp", 2222, "localhost", 22),
      OSM::Core::Forwards::Forward.new("tcp", 8080, "localhost", 80),
      OSM::Core::Forwards::Forward.new("udp", 15353, "localhost", 53)
    ]
    wanted = [
      OSM::Core::Forwards::Forward.new("tcp", 2222, "localhost", 22),
      OSM::Core::Forwards::Forward.new("tcp", 8080, "localhost", 8000)
    ]
    assert_equal [["15353/udp"], ["8080:8000"]], OSM::Core::Forwards.plan(wanted, current)
    assert_equal [[], []], OSM::Core::Forwards.plan(current, current)
  end

  def test_forwards_are_read_from_the_machines_settings
    info = { "configuration" => { "forwards" => [
      { "transport" => "udp", "hostPort" => 15353, "guest" => "127.0.0.53", "guestPort" => 53 }
    ] } }
    assert_equal [OSM::Core::Forwards::Forward.new("udp", 15353, "127.0.0.53", 53)], OSM::Core::Forwards.of(info)
    assert_equal [], OSM::Core::Forwards.of(nil)
  end

  def test_other_machines_ports_are_in_use_on_both_loopbacks
    machines = [
      { "configuration" => { "id" => "MINE", "forwards" => [{ "hostPort" => 2222, "guestPort" => 22 }] } },
      { "configuration" => { "id" => "OTHER", "forwards" => [{ "hostPort" => 2200, "guestPort" => 22 }] } },
      { "status" => { "id" => "NEW" } }
    ]
    used = OSM::Core::Forwards.used_by_others(machines, "MINE")
    assert_equal [2200], used.keys
    assert used[2200].include?("127.0.0.1")
    assert used[2200].include?("*")
  end

  def test_host_ports_come_from_the_running_forwards
    info = { "forwards" => [{ "forward" => { "hostPort" => 2222, "guestPort" => 22 }, "state" => "listening" }] }
    assert_equal({ 2222 => 22 }, OSM::Core::Forwards.host_ports(info))
  end
end

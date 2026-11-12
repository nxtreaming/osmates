require_relative "test_helper"

class SharesTest < Minitest::Test
  def setup
    @library = FakeLibrary.new
    @library.add("dev")
    @data = Dir.mktmpdir("vagrant-osmates-data-")
    @shares = OSM::Core::Shares.new(@library.driver, "dev", @data)
  end

  def teardown
    @library.close
    FileUtils.rm_rf(@data)
  end

  def folders
    {
      "/vagrant" => { guestpath: "/vagrant", hostpath: "/Users/dat/web" },
      "/srv/data" => { guestpath: "/srv/data", hostpath: "/Users/dat/data", read_only: true, events: false }
    }
  end

  def test_prepare_shares_each_folder_and_remembers_the_names
    assert_empty @shares.prepare(folders)
    assert_equal [
      ["vm", "set", "dev", "--share", "vagrant=/Users/dat/web", "--json"],
      ["vm", "set", "dev", "--share", "srv-data=/Users/dat/data", "--read-only", "--no-events", "--json"]
    ], @library.calls_of("vm", "set")
    assert_equal %w[vagrant srv-data], @shares.recorded
  end

  def test_prepare_takes_away_shares_it_made_before
    @shares.prepare(folders)
    @library.forget_calls
    @shares.prepare("/vagrant" => folders["/vagrant"])
    assert_equal ["vm", "set", "dev", "--unshare", "srv-data", "--json"], @library.calls_of("vm", "set").first
    assert_equal %w[vagrant], @library.machine("dev")["shares"].map { |share| share["name"] }
  end

  def test_shares_the_template_had_stay
    @library.update { |state| state["machines"]["dev"]["shares"] = [{ "name" => "code", "folder" => "file:///x/" }] }
    @shares.prepare(folders)
    @shares.cleanup
    assert_equal %w[code], @library.machine("dev")["shares"].map { |share| share["name"] }
    assert_empty @shares.recorded
  end

  def test_a_writable_share_with_a_repository_warrants_a_caution
    @library.update { |state| state["repositories"] = %w[vagrant srv-data] }
    cautions = @shares.prepare(folders)
    assert_equal 1, cautions.length
    assert_match(%r{\AThe machine can change /Users/dat/web, which holds a Git repository}, cautions.first)
  end

  def test_guest_paths_wait_for_the_mounts
    @shares.prepare(folders)
    @library.update { |state| state["machines"]["dev"]["state"] = "running" }
    assert_equal({ "/vagrant" => "/mnt/osmates/vagrant", "/srv/data" => "/mnt/osmates/srv-data" },
                 @shares.guest_paths(folders))
  end

  def test_a_share_the_guest_did_not_mount_says_why
    @shares.prepare(folders)
    @library.update do |state|
      state["machines"]["dev"]["state"] = "running"
      state["shares_unmounted"] = "The guest has no virtiofs driver."
    end
    error = assert_raises(OSM::Core::ShareFailed) { @shares.guest_paths(folders) }
    assert_equal "The guest did not mount the share vagrant: The guest has no virtiofs driver.", error.message
  end

  def test_names_that_collide_get_told_apart
    names = OSM::Core::Shares.names("/a/b" => { guestpath: "/a/b" }, "/a-b" => { guestpath: "/a-b" })
    assert_equal "a-b", names["/a/b"]
    assert_match(/\Aa-b-[0-9a-f]{8}\z/, names["/a-b"])
  end
end

class MountTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir("vagrant-osmates-mount-")
    @share = File.join(@root, "share it's")
    FileUtils.mkdir_p(@share)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def link(target)
    system("/bin/sh", "-c", OSM::Core::Mount.script(@share, target), err: File::NULL)
  end

  def test_links_a_missing_path
    target = File.join(@root, "deep", "vagrant dir")
    assert link(target)
    assert_equal @share, File.readlink(target)
  end

  def test_replaces_a_link_and_an_empty_folder
    target = File.join(@root, "vagrant")
    File.symlink("/elsewhere", target)
    assert link(target)
    assert_equal @share, File.readlink(target)
    other = File.join(@root, "empty")
    FileUtils.mkdir_p(other)
    assert link(other)
    assert_equal @share, File.readlink(other)
  end

  def test_leaves_a_folder_with_files
    target = File.join(@root, "full")
    FileUtils.mkdir_p(target)
    File.write(File.join(target, "keep"), "")
    refute link(target)
    assert File.file?(File.join(target, "keep"))
    file = File.join(@root, "file")
    File.write(file, "")
    refute link(file)
  end
end

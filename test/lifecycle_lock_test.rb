# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "minitest/autorun"
require "kitchen/driver/virtualbox"

class LifecycleLockTest < Minitest::Test
  Instance = Struct.new(:name, :logger, :transport, :state_path)

  def setup
    @root = Dir.mktmpdir
    state_path = File.join(@root, "actual-state", "default-linux.yml")
    @lock = "#{state_path}.virtualbox.lock"
    @driver = Kitchen::Driver::Virtualbox.new(kitchen_root: File.join(@root, "config"))
    @driver.finalize_config!(Instance.new("default-linux", Logger.new(File::NULL), {}, state_path))
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_holds_the_lock_next_to_saved_state_and_releases_it_after_failure
    inode = nil
    assert_raises(RuntimeError) do
      @driver.with_instance_lifecycle do
        inode = File.stat(@lock).ino
        File.open(@lock, File::RDWR) do |contender|
          refute(contender.flock(File::LOCK_EX | File::LOCK_NB))
        end
        raise "lifecycle failed"
      end
    end

    assert_equal(:retried, @driver.with_instance_lifecycle { :retried })
    assert_equal(inode, File.stat(@lock).ino)
    assert_equal(0o600, File.stat(@lock).mode & 0o777)
  end

  def test_refuses_a_symlink_in_place_of_the_lock
    FileUtils.mkdir_p(File.dirname(@lock))
    target = File.join(@root, "unrelated")
    File.write(target, "untouched")
    File.symlink(target, @lock)

    error = assert_raises(Kitchen::ActionFailed) { @driver.with_instance_lifecycle { flunk } }
    assert_match(/Could not use the VirtualBox lifecycle lock/, error.message)
    assert_equal("untouched", File.read(target))
  end
end

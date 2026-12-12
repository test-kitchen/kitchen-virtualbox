# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "minitest/autorun"
require "kitchen/driver/virtualbox"

class VirtualboxPublicationTest < Minitest::Test
  State = Struct.new(:read) do
    def write_atomically(state)
      self.read = state
    end
  end

  class Registry
    attr_accessor :failure, :status, :on_prepare, :on_publish
    attr_reader :resumes, :uploads, :verified

    def initialize
      @resumes = []
      @uploads = []
      @verified = []
      @status = "unreleased"
    end

    def coordinates
      ["https://registry.example", "team/ubuntu", "1.2.3", "virtualbox", "arm64"]
    end

    def release_key
      Digest::SHA256.hexdigest(coordinates.take(3).join("\0"))
    end

    def prepare(resume:)
      @resumes << resume
      on_prepare&.call
      status
    end

    def publish(archive, active:, checksum:)
      @uploads << [File.read(archive), active, checksum]
      on_publish&.call
      raise Kitchen::ActionFailed, "Upload failed" if failure

      "release"
    end

    def verify_release(checksum, bytes)
      @verified << [checksum, bytes]
      "release"
    end
  end

  def setup
    @root = File.realpath(Dir.mktmpdir)
    @registry = Registry.new
    @source = { virtualbox_token: SecureRandom.uuid, virtualbox_uuid: SecureRandom.uuid,
                instance_session_id: SecureRandom.uuid, last_action_id: SecureRandom.uuid }
    @state = State.new(@source.dup)
    @directory = File.join(@root, ".kitchen", "virtualbox-#{@source.fetch(:virtualbox_token)}")
    FileUtils.mkdir_p(@directory, mode: 0o700)
    @file = File.join(@directory, "publish-#{@registry.release_key}.box")
    @exports = 0
    @sha = Digest::SHA256.hexdigest("verified")
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_retry_reuses_exact_private_bytes_and_clears_only_publication_state
    retain
    assert_equal(0o600, File.stat(@file).mode & 0o777)
    pending = @state.read.fetch(:virtualbox_publications).values.first
    assert_equal([@sha, 8, @registry.coordinates], pending.values_at(:sha256, :bytes, :destination))
    assert_equal("release", publish)
    assert_equal(@source, @state.read)
    assert_equal(1, @exports)
    assert_equal([false, true], @registry.resumes)
    assert_equal([["verified", false, @sha]] * 2, @registry.uploads)
    refute_path_exists(@file)
  end

  def test_lost_response_reconciles_an_active_release
    retain
    @registry.status = "active"
    assert_equal("release", publish)
    assert_equal(["verified", true, @sha], @registry.uploads.last)
    assert_equal(1, @exports)
  end

  def test_reconciles_a_crash_after_unlink
    retain
    @state.read[:virtualbox_publications].values.first[:released] = true
    File.unlink(@file)
    assert_equal("release", publish)
    assert_equal([[@sha, 8]], @registry.verified)
    assert_equal([false], @registry.resumes)
    assert_equal(@source, @state.read)
  end

  def test_rejects_different_verification_session_or_source_before_contacting_registry
    retain
    @source.each_key do |key|
      assert_raises(Kitchen::ActionFailed) { publish(@source.merge(key => SecureRandom.uuid)) }
    end
    assert_equal([false], @registry.resumes)
    assert_path_exists(@file)
  end

  def test_rejects_a_preexisting_archive_without_a_checkpoint
    File.write(@file, "existing")
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_empty(@registry.resumes)
    assert_equal("existing", File.read(@file))
  end

  def test_rejects_tampered_missing_replaced_or_linked_archives
    retain
    File.chmod(0o644, @file)
    assert_raises(Kitchen::ActionFailed) { publish }
    File.chmod(0o600, @file)
    File.write(@file, "modified")
    assert_raises(Kitchen::ActionFailed) { publish }
    File.write(@file, "verified")
    File.rename(@file, "#{@file}.original")
    assert_raises(Kitchen::ActionFailed) { publish }
    File.symlink("#{@file}.original", @file)
    assert_raises(Kitchen::ActionFailed) { publish }
    File.unlink(@file)
    File.link("#{@file}.original", @file)
    assert_raises(Kitchen::ActionFailed) { publish }
    File.unlink(@file)
    File.write(@file, "verified", perm: 0o600)
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal([false], @registry.resumes)
    assert_equal(1, @exports)
  end

  def test_rechecks_archive_after_preparation_and_before_unlink
    retain
    @registry.on_prepare = -> { File.write(@file, "modified") }
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal(1, @registry.uploads.size)
    File.write(@file, "verified")
    @registry.on_prepare = nil
    @registry.on_publish = -> { File.write(@file, "replaced") }
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal("replaced", File.read(@file))
  end

  def test_rechecks_the_file_after_each_checkpoint
    file = @file
    replace_on = :first
    @state.define_singleton_method(:write_atomically) do |state|
      self.read = state
      entry = state.fetch(:virtualbox_publications).values.first
      File.write(file, "modified") if replace_on == :first || entry[:released]
    end

    assert_raises(Kitchen::ActionFailed) { publish }
    assert_empty(@registry.uploads)
    File.write(@file, "verified")
    replace_on = :last
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal(1, @registry.uploads.size)
    assert_equal("modified", File.read(@file))
  end

  def test_never_overwrites_replaced_state
    @registry.on_publish = -> { @state.read = { replacement: true } }
    assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal({ replacement: true }, @state.read)
    assert_path_exists(@file)
  end

  def test_destroy_after_failed_upload_discards_only_the_recorded_archive
    retain
    other = File.join(@directory, "personal.box")
    File.write(other, "keep")
    driver.destroy(@state.read)
    refute_path_exists(@file)
    refute(@state.read.key?(:virtualbox_publications))
    assert_equal("keep", File.read(other))
  end

  def test_missing_vm_replacement_discards_a_failed_upload_before_changing_identity
    retain
    driver.send(:reset_missing_vm, @state.read)
    refute_path_exists(@file)
    refute(@state.read.key?(:virtualbox_publications))
    refute_equal(@source[:virtualbox_token], @state.read[:virtualbox_token])
  end

  def test_destroy_refuses_unowned_replaced_and_linked_publications
    retain
    state = @state.read
    other = File.join(@directory, "publish-unknown.box")
    File.write(other, "unknown")
    error = assert_raises(Kitchen::ActionFailed) { driver.destroy(state) }
    assert_match(/Inspect the retained/, error.message)
    assert_path_exists(@file)
    assert_equal("unknown", File.read(other))
    File.unlink(other)
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state.merge(instance_session_id: SecureRandom.uuid)) }
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state.merge(virtualbox_uuid: SecureRandom.uuid)) }
    record = state.fetch(:virtualbox_publications).values.first
    record[:destination][2] = "2.0.0"
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state) }
    record[:destination][2] = "1.2.3"
    File.link(@file, "#{@file}.link")
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state) }
    File.unlink("#{@file}.link")
    File.rename(@file, "#{@file}.original")
    File.symlink("#{@file}.original", @file)
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state) }
    File.unlink(@file)
    File.write(@file, "verified", perm: 0o600)
    assert_raises(Kitchen::ActionFailed) { driver.destroy(state) }
    assert_path_exists(@file)
    assert(state.key?(:virtualbox_publications))
  end

  private

  def driver
    instance = Struct.new(:name, :logger, :transport).new("source", Logger.new(File::NULL), {})
    driver = Kitchen::Driver::Virtualbox.new(kitchen_root: @root)
    driver.finalize_config!(instance)
    driver.define_singleton_method(:vbox) do |*args|
      raise "Unexpected provider mutation" unless args == %w{list vms}

      ""
    end
    driver
  end

  def retain
    @registry.failure = true
    error = assert_raises(Kitchen::ActionFailed) { publish }
    assert_equal("Upload failed", error.message)
    @registry.failure = false
  end

  def publish(source = @source)
    publication = Kitchen::Driver::VirtualboxPublication.new(@directory, @state, @state.read, @registry, source)
    publication.publish(progress: nil, check: -> {}) do |file|
      @exports += 1
      File.write(file, "verified", mode: "wx", perm: 0o600)
    end
  end
end

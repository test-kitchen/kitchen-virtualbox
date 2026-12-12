# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "digest"
require "fileutils"
require "json"
require "kitchen"
require "kitchen/driver/base"
require "kitchen/box/catalog"
require "kitchen/cli"
require "kitchen/driver/virtualbox"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "shellwords"
require "timeout"
require "tmpdir"
require "yaml"

class BlankDiskTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir
    @registry = File.join(@root, "vm.json")
    @external_disk = File.join(@root, "external.vdi")
    File.write(@external_disk, "unrelated disk")
    @vboxmanage = File.join(@root, "VBoxManage")
    File.write(@vboxmanage, "#!#{RbConfig.ruby}\n" + File.read(File.join(__dir__, "support", "blank_disk_vboxmanage.rb")))
    File.chmod(0o700, @vboxmanage)
    File.write(File.join(@root, "box.ovf"), "")
    File.write(File.join(@root, "metadata.json"), '{"provider":"virtualbox"}')
    Dir.chdir(@root) { system("tar", "-cf", "local.box", "metadata.json", "box.ovf", exception: true) }
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_create_and_destroy_a_blank_disk_and_preserve_external_media
    configure(512)
    assert_kitchen "create"
    boot_disk = registry.fetch("disks").fetch("Storage-0-0")
    disk = registry.fetch("disks").fetch("Storage-2-0")
    assert_equal "512", File.read(disk)
    assert_kitchen "create"
    assert_equal disk, registry.fetch("disks").fetch("Storage-2-0")

    assert_kitchen "destroy"
    refute File.exist?(boot_disk)
    refute File.exist?(disk)
    refute File.exist?(@registry)
    assert_equal "unrelated disk", File.read(@external_disk)
  end

  def test_exported_box_boots_through_the_local_box_consumer
    box = export_boot_disk(Kitchen::Box::Catalog.host_architecture)
    assert_kitchen "destroy"
    configure(box: box)
    assert_kitchen "create"
    assert_equal "running", registry.fetch("state")
    assert_equal "prepared guest", File.read(registry.fetch("disks").fetch("Storage-0-0"))
    assert_kitchen "destroy"
    assert_path_exists(File.join(@root, box))
    assert_empty JSON.parse(File.read(File.join(@root, "media.json")))
  end

  def test_rejects_wrong_architecture_from_export_before_import
    other = Kitchen::Box::Catalog.host_architecture == "arm64" ? "amd64" : "arm64"
    if defined?(Kitchen::Box::Package)
      box = export_boot_disk(other)
      assert_kitchen "destroy"
      imports = File.read(File.join(@root, "imports.log"))
    else
      # Legacy Core can consume a box built with the shared publisher.
      box = "foreign.box"
      File.write(File.join(@root, "metadata.json"), JSON.generate(provider: "virtualbox", architecture: other))
      assert system("tar", "-cf", box, "box.ovf", "metadata.json", chdir: @root)
      imports = nil
    end
    configure(box: box)
    output, status = kitchen("create")
    refute status.success?, output
    assert_includes output, other
    assert_includes output, Kitchen::Box::Catalog.host_architecture
    log = File.join(@root, "imports.log")
    imports ? assert_equal(imports, File.read(log)) : refute_path_exists(log)
    refute_path_exists(@registry)
    assert_kitchen "destroy"
  end

  def test_destroy_recovers_after_a_retained_export_copy_is_resolved
    catalog = File.join(@root, "catalog")
    cache = File.join(@root, "cache")
    Dir.mkdir(catalog)
    archive = File.join(catalog, "local.box")
    FileUtils.cp(File.join(@root, "local.box"), archive)
    entry = { name: "demo", version: "1.0.0", provider: "virtualbox", architecture: Kitchen::Box::Catalog.host_architecture,
              file: "local.box", bytes: File.size(archive), sha256: Digest::SHA256.file(archive).hexdigest }
    File.write(File.join(catalog, "manifest.json"), JSON.generate([entry]))
    configure(box: { "name" => "demo", "version" => "1.0.0" })
    assert_kitchen "create"
    leases = Dir.glob(File.join(cache, "*", "leases", "*"))
    assert_equal 1, leases.size
    original = registry
    directory = File.dirname(original.fetch("disks").fetch("Storage-0-0"))
    original["state"] = "poweroff"
    original.fetch("disks").delete("Storage-1-0")
    File.write(@registry, JSON.generate(original))
    public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPUYYLlm5g+B8UeI8gSKl1VQwENszGyjUPZpP8bOtfLI"
    File.write(File.join(directory, "no-kitchen-key"), JSON.generate(version: 1, uuid: original.fetch("uuid"),
      keys: [["vagrant", "/home/vagrant", public_key]]))
    saved = File.join(@root, ".kitchen", "default-virtualbox.yml")
    lease = YAML.safe_load_file(saved).fetch("box_cache_lease")
    output, status = kitchen(export_command)
    refute status.success?, output
    assert_includes output, "simulated copy unregister failure"
    copy_record = File.join(@root, "copy.json")
    copy = File.dirname(JSON.parse(File.read(copy_record)).fetch("disk"))
    [export_command, "destroy"].each do |action|
      output, status = kitchen(action)
      refute status.success?, output
      assert_includes output, copy
      assert_equal original, registry
      assert_equal lease, YAML.safe_load_file(saved).fetch("box_cache_lease")
      assert_path_exists leases.first
      refute_path_exists File.join(@root, "default-virtualbox.box")
    end
    File.delete(copy_record)
    FileUtils.remove_entry_secure(copy)
    assert_kitchen "destroy"
    refute_path_exists saved
    refute_path_exists leases.first
    refute_path_exists @registry
    assert_empty JSON.parse(File.read(File.join(@root, "media.json")))
  end

  def test_retry_after_attachment_fails_reuses_the_created_disk
    configure(512)
    File.write(File.join(@root, "fail-attach-once"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated attach failure/, output)
    inventory_path = File.join(@root, "media.json")
    inventory = JSON.parse(File.read(inventory_path))
    disk = inventory.values.find { |path| path.include?("test-disk-") }
    assert File.file?(disk)

    assert_kitchen "create"
    assert_equal disk, registry.fetch("disks").fetch("Storage-2-0")
    assert_equal inventory, JSON.parse(File.read(inventory_path))

    assert_kitchen "destroy"
    refute File.exist?(disk)
  end

  def test_destroy_preserves_an_unrelated_disk_inside_the_instance_directory
    configure(512)
    assert_kitchen "create"
    vm = registry
    owned_disk = vm.fetch("disks").fetch("Storage-2-0")
    unrelated_disk = File.join(File.dirname(owned_disk), "test-disk.vdi")
    File.write(unrelated_disk, "unrelated disk inside the instance directory")
    vm.fetch("disks")["Storage-1-0"] = unrelated_disk
    File.write(@registry, JSON.generate(vm))

    assert_kitchen "destroy"
    refute File.exist?(owned_disk)
    assert_equal "unrelated disk inside the instance directory", File.read(unrelated_disk)
  end

  def test_destroy_removes_a_relocated_owned_disk_and_preserves_a_relocated_unrelated_disk
    configure
    assert_kitchen "create"
    vm = registry
    media_path = File.join(@root, "media.json")
    media = JSON.parse(File.read(media_path))
    boot = vm.fetch("disks").fetch("Storage-0-0")
    unrelated = File.join(File.dirname(boot), "unrelated.vdi")
    File.write(unrelated, "unrelated disk")
    media["22222222-2222-4222-8222-222222222222"] = unrelated
    vm.fetch("disks")["Storage-1-0"] = unrelated

    relocated_boot = relocate_disk(boot, vm, media)
    relocated_unrelated = relocate_disk(unrelated, vm, media)
    File.write(@registry, JSON.generate(vm))
    File.write(media_path, JSON.generate(media))

    assert_kitchen "destroy"
    refute File.exist?(relocated_boot)
    assert_equal "unrelated disk", File.read(relocated_unrelated)
  end

  def test_destroy_rechecks_foreign_attachments_on_retry
    configure
    assert_kitchen "create"
    vm = registry
    media_path = File.join(@root, "media.json")
    media = JSON.parse(File.read(media_path))
    boot = vm.fetch("disks").fetch("Storage-0-0")
    id = media.key(boot)

    relocated_boot = relocate_disk(boot, vm, media)
    File.write(@registry, JSON.generate(vm))
    File.write(media_path, JSON.generate(media))
    File.write(File.join(@root, "fail-unregister-once"), "")

    output, status = kitchen("destroy")
    refute status.success?, output
    assert_match(/simulated unregister failure/, output)
    assert_equal relocated_boot, registry.fetch("disks").fetch("Storage-0-0")

    vm = registry
    vm["foreign_attachments"] = { id => "22222222-2222-4222-8222-222222222222" }
    File.write(@registry, JSON.generate(vm))
    assert_kitchen "destroy"
    assert_equal "boot disk", File.read(relocated_boot)
  end

  def test_destroy_after_attachment_fails_removes_the_unattached_disk
    configure(512)
    File.write(File.join(@root, "fail-attach-once"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated attach failure/, output)
    disk = JSON.parse(File.read(File.join(@root, "media.json"))).values.find { |path| path.include?("test-disk-") }
    assert File.file?(disk)
    assert_kitchen "destroy"
    refute File.exist?(disk)
    assert_equal "unrelated disk", File.read(@external_disk)
  end

  def test_destroy_preserves_replacement_file_at_an_owned_disk_path
    configure(512)
    assert_kitchen "create"
    disk = registry.fetch("disks").fetch("Storage-2-0")
    replacement = "#{disk}.replacement"
    File.write(replacement, "replacement disk")
    File.rename(replacement, disk)

    assert_kitchen "destroy"
    assert_equal "replacement disk", File.read(disk)
  end

  def test_destroy_refuses_to_delete_a_vm_with_snapshot_only_media
    configure(512)
    assert_kitchen "create"
    vm = registry
    vm["snapshot_disks"] = [vm.fetch("disks").delete("Storage-1-0")]
    File.write(@registry, JSON.generate(vm))

    output, status = kitchen("destroy")
    refute status.success?, output
    assert_match(/snapshot media ownership is unverified/, output)
    assert_equal vm, registry
    assert_equal "unrelated disk", File.read(@external_disk)
  end

  def test_destroy_preserves_replacement_medium_with_a_different_uuid
    configure(512)
    assert_kitchen "create"
    disk = registry.fetch("disks").fetch("Storage-2-0")
    registry_path = File.join(@root, "media.json")
    media = JSON.parse(File.read(registry_path))
    media.delete(media.key(disk))
    media["22222222-2222-4222-8222-222222222222"] = disk
    File.write(registry_path, JSON.generate(media))

    assert_kitchen "destroy"
    assert_equal "512", File.read(disk)
  end

  def test_create_after_vm_disappears_uses_a_new_blank_disk
    configure(512)
    assert_kitchen "create"
    old_vm = registry
    old_disk = old_vm.fetch("disks").fetch("Storage-2-0")
    File.write(old_disk, "old guest data")
    File.delete(@registry)

    assert_kitchen "create"
    new_vm = registry
    new_disk = new_vm.fetch("disks").fetch("Storage-2-0")
    refute_equal old_vm.fetch("uuid"), new_vm.fetch("uuid")
    refute_equal old_disk, new_disk
    assert_equal "512", File.read(new_disk)
    assert_kitchen "destroy"
    assert_equal "old guest data", File.read(old_disk)
  end

  def test_omitting_the_option_preserves_the_default_disk_layout
    configure
    assert_kitchen "create"
    assert_equal %w{Storage-0-0 Storage-1-0}, registry.fetch("disks").keys
    assert_kitchen "destroy"
  end

  def test_invalid_disk_size_fails_before_creating_a_vm
    configure(0)
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/disk_size_mib must be a positive integer/, output)
    refute File.exist?(@registry)
  end

  def test_two_kitchen_creates_serialize_before_reading_saved_state
    hook_available = Kitchen::Driver::Base.public_method_defined?(:with_instance_lifecycle)
    skip "Requires Test Kitchen's pre-state-read lifecycle hook" unless ENV["TEST_KITCHEN_PATH"] || hook_available

    assert hook_available, "Load the lifecycle hook from the selected Test Kitchen"
    first_entered = File.join(@root, "first-entered")
    second_entered = File.join(@root, "second-entered")
    state_reads = File.join(@root, "transition-state-reads")
    release = File.join(@root, "release-create")
    hold = "touch #{Shellwords.escape(first_entered)}; until test -f #{Shellwords.escape(release)}; do sleep 0.05; done"
    configure(lifecycle: { "pre_create" => [{ "local" => hold }] })
    probe = File.join(@root, "probe.rb")
    File.write(probe, <<~RUBY)
      require "kitchen/driver/virtualbox"
      Kitchen::Driver::Virtualbox.prepend(Module.new do
        def with_instance_lifecycle(&transition)
          File.write(#{second_entered.inspect}, "")
          super do
            Thread.current[:virtualbox_test_lifecycle_locked] = true
            transition.call
          ensure
            Thread.current[:virtualbox_test_lifecycle_locked] = nil
          end
        end
      end)
      Kitchen::StateFile.prepend(Module.new do
        def read
          if caller_locations(1, 1).first.base_label == "transition_to"
            File.open(#{state_reads.inspect}, "a") { |log| log.puts(!!Thread.current[:virtualbox_test_lifecycle_locked]) }
          end
          super
        end
      end)
    RUBY

    first = start_kitchen_create
    wait_for_file(first_entered, first)
    second = start_kitchen_create("-r", probe)
    if Kitchen::StateFile.method_defined?(:with_publication_lock)
      # Core refuses concurrent actions before the driver's blocking lock.
      rejected_output, rejected_child = second
      assert rejected_child.join(30), "Concurrent create did not return"
      refute rejected_child.value.success?
      assert_match(/Lifecycle action or publication already running/, rejected_output.read)
      refute_path_exists second_entered
      refute_path_exists state_reads
      rejected_output.close
      FileUtils.touch(release)
      assert first.last.join(30), "First create did not finish"
      second = start_kitchen_create("-r", probe)
    end
    wait_for_file(second_entered, second)
    FileUtils.touch(release)
    [first, second].each do |output, child|
      assert child.join(30), "Kitchen create did not finish"
      assert child.value.success?, output.read
    end

    state_file = File.join(@root, ".kitchen", "default-virtualbox.yml")
    uuid = registry.fetch("uuid")
    assert_equal ["true"], File.readlines(state_reads, chomp: true), "Second create must read transition state under the lock"
    assert_equal [uuid], File.readlines(File.join(@root, "imports.log"), chomp: true)
    assert_equal [state_file], Dir.glob(File.join(@root, ".kitchen", "*.yml"))
    assert_equal uuid, YAML.safe_load_file(state_file).fetch("virtualbox_uuid")
    assert_kitchen "destroy"
    refute File.exist?(@registry)
    refute File.exist?(state_file)
    assert_empty JSON.parse(File.read(File.join(@root, "media.json")))
  ensure
    FileUtils.touch(release) if release
    [first, second].compact.each do |output, child|
      Process.kill("KILL", child.pid) if child.alive?
      child.join
      output.close
    end
  end

  private

  def start_kitchen_create(*options)
    input, output, child = Open3.popen2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), *options,
      kitchen_executable, "create", "default-virtualbox", chdir: @root)
    input.close
    [output, child]
  end

  def wait_for_file(path, process)
    output, child = process
    Timeout.timeout(15, Timeout::Error, "Kitchen did not reach #{File.basename(path)}") do
      until File.exist?(path)
        flunk output.read unless child.alive?

        sleep 0.05
      end
    end
  end

  def relocate_disk(path, vm, media)
    directory = File.join(File.dirname(path), "renamed")
    FileUtils.mkdir_p(directory)
    destination = File.join(directory, File.basename(path))
    File.rename(path, destination)
    media[media.key(path)] = destination
    vm.fetch("disks")[vm.fetch("disks").key(path)] = destination
    destination
  end

  def export_command
    Kitchen::CLI.const_defined?(:SnapshotCLI) ? %w{snapshot export} : "package"
  end

  def export_boot_disk(architecture)
    configure
    assert_kitchen "create"
    vm = registry
    vm["state"] = "poweroff"
    vm["platform"] = architecture == "arm64" ? "ARM" : "x86"
    vm.fetch("disks").delete("Storage-1-0")
    File.write(vm.fetch("disks").fetch("Storage-0-0"), "prepared guest")
    File.write(@registry, JSON.generate(vm))
    assert_kitchen export_command
    assert_equal vm, registry
    "default-virtualbox.box"
  end

  def configure(size = nil, lifecycle: nil, box: "local.box")
    config = {
      "driver" => { "name" => "virtualbox", "box" => box, "vboxmanage" => @vboxmanage, "insert_key" => false },
      "transport" => { "name" => "dummy" },
      "provisioner" => { "name" => "dummy" },
      "platforms" => [{ "name" => "virtualbox" }],
      "suites" => [{ "name" => "default" }],
    }
    if box.is_a?(Hash)
      config["driver"].merge!("box_cache" => File.join(@root, "cache"), "box_manifest" => "catalog/manifest.json")
    end
    config["driver"]["disk_size_mib"] = size unless size.nil?
    config["lifecycle"] = lifecycle if lifecycle
    File.write(File.join(@root, "kitchen.yml"), YAML.dump(config))
  end

  def registry
    JSON.parse(File.read(@registry))
  end

  def kitchen(action)
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__),
      kitchen_executable, *Array(action), "default-virtualbox", chdir: @root)
    log = File.join(@root, ".kitchen", "logs", "default-virtualbox.log")
    output += File.read(log) if !status.success? && File.file?(log)
    [output, status]
  end

  def kitchen_executable
    if ENV["TEST_KITCHEN_PATH"]
      File.expand_path("bin/kitchen", ENV.fetch("TEST_KITCHEN_PATH"))
    else
      Gem.bin_path("test-kitchen", "kitchen")
    end
  end

  def assert_kitchen(action)
    output, status = kitchen(action)
    assert status.success?, output
  end
end

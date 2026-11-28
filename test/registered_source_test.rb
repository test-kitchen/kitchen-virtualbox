# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require "yaml"

class RegisteredSourceTest < Minitest::Test
  SOURCE = "11111111-1111-4111-8111-111111111111".freeze
  FOREIGN = "22222222-2222-4222-8222-222222222222".freeze

  def setup
    @root = Dir.mktmpdir
    @registry = File.join(@root, "registry.json")
    @vboxmanage = File.join(@root, "VBoxManage")
    File.write(@vboxmanage, "#!#{RbConfig.ruby}\n" + File.read(File.join(__dir__, "support", "vboxmanage.rb")))
    File.chmod(0o700, @vboxmanage)
    @configuration = File.join(@root, "kitchen.yml")
    File.write(@configuration, <<~YAML)
      driver:
        name: virtualbox
        vboxmanage: #{@vboxmanage}
        source_vm: Disposable source
        insert_key: false
      transport:
        name: dummy
      provisioner:
        name: dummy
      platforms:
        - name: virtualbox
      suites:
        - name: default
    YAML
    source_state("poweroff")
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_create_runs_a_full_clone_and_destroy_preserves_the_source
    source = registry.fetch(SOURCE)
    source.merge!("nic2" => "nat", "share" => "inherited-share", "forwarding1" => "web", "forwarding2" => "other-web", "cable1" => "off")
    File.write(@registry, JSON.generate(SOURCE => source))

    assert_kitchen "create"
    assert_equal 2, registry.size
    uuid, vm = registry.find { |id, _| id != SOURCE }
    assert_equal "running", vm.fetch("state")
    assert_equal SOURCE, vm.fetch("source")
    assert_equal "none", vm.fetch("nic2")
    refute vm.key?("share")
    refute vm.key?("forwarding1")
    assert File.directory?(File.join(@root, ".kitchen", "virtualbox-#{uuid}"))
    assert_kitchen "destroy"
    assert_equal({ SOURCE => source }, registry)
    refute File.exist?(File.join(@root, ".kitchen", "virtualbox-#{uuid}"))
  end

  def test_full_clone_applies_network_and_hardware_overrides_and_reuses_them
    source = registry.fetch(SOURCE).merge("nic2" => "nat", "nic3" => "bridged",
      "forwarding1" => "inherited-ssh", "forwarding2" => "inherited-web", "cpus" => "1", "memory" => "1024")
    File.write(@registry, JSON.generate(SOURCE => source))

    configure_clone_network
    assert_match(%r{ip -4 address replace 192[.]0[.]2[.]31/24}, assert_kitchen("create"))
    assert_kitchen "create"
    assert_clone_network

    assert_kitchen "destroy"
    assert_equal({ SOURCE => source }, registry)
  end

  def test_clone_reapplies_its_shared_folder_after_poweroff
    config = File.read(@configuration).sub("source_vm: Disposable source", <<~YAML.chomp)
      source_vm: Disposable source
        synced_folders:
          - [., /mnt/kitchen, {readonly: true}]
    YAML
    File.write(@configuration, config)

    assert_kitchen "create"
    current = registry
    uuid, clone = current.find { |id, _| id != SOURCE }
    shares = clone.fetch("managed_shares").dup
    assert_equal 1, shares.length
    clone["state"] = "poweroff"
    File.write(@registry, JSON.generate(current))

    assert_kitchen "create"
    assert_equal shares, registry.fetch(uuid).fetch("managed_shares")
  end

  def test_cannot_switch_a_registered_clone_to_an_imported_box
    assert_kitchen "create"
    current = registry
    File.write(@configuration, File.read(@configuration).sub("source_vm: Disposable source", "box: replacement.box"))

    [current, current.select { |id, _| id == SOURCE }].each do |registered|
      File.write(@registry, JSON.generate(registered))
      output, status = kitchen("create")
      refute status.success?, output
      assert_match(/Run kitchen destroy before switching/, output)
      assert_equal registered, registry
    end
  end

  def test_missing_clone_requires_cleanup_before_recreating
    assert_kitchen "create"
    original_source = registry.fetch(SOURCE)
    File.write(@registry, JSON.generate(SOURCE => original_source))

    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/registered VirtualBox clone is missing.*Run kitchen destroy/, output)
    assert_equal({ SOURCE => original_source }, registry)

    assert_kitchen "destroy"
    assert_kitchen "create"
    assert_equal 2, registry.size
  end

  def test_running_source_is_rejected_before_cloning
    source_state("running")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/must be powered off.*running/i, output)
    assert_kitchen "destroy"
    assert_equal({ SOURCE => { "name" => "Disposable source", "state" => "running" } }, registry)
  end

  def test_existing_full_clone_does_not_silently_become_linked
    assert_kitchen "create"
    state_path = File.join(@root, ".kitchen", "default-virtualbox.yml")
    state = YAML.safe_load_file(state_path, permitted_classes: [Symbol])
    state.delete("virtualbox_clone_request")
    File.write(state_path, YAML.dump(state))
    File.write(@configuration, File.read(@configuration).sub("source_vm: Disposable source",
      "source_vm: Disposable source\n  source_snapshot: clean template"))

    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/Run kitchen destroy before recreating/, output)
  end

  def test_create_refuses_an_ambiguous_snapshot_name
    source = configure_linked_clone
    config = source.fetch("config")
    second = '<Snapshot uuid="{bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb}" name="clean template"/>'
    File.write(config, File.read(config).sub("</Machine>", "#{second}</Machine>"))

    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/Select an existing, unique VirtualBox source snapshot/, output)
    assert_equal({ SOURCE => source }, registry)
  end

  def test_destroy_cleans_up_a_linked_clone_after_failed_creation
    source = configure_linked_clone
    File.write(File.join(@root, "fail_clone_once"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated clone failure/, output)
    uuid, clone = registry.find { |id, _| id != SOURCE }
    assert File.file?(clone.fetch("config"))

    assert_kitchen "destroy"
    assert_equal({ SOURCE => source }, registry)
    refute File.exist?(File.join(@root, ".kitchen", "virtualbox-#{uuid}"))
  end

  def test_destroy_refuses_a_linked_vm_moved_outside_its_instance_directory
    configure_linked_clone
    assert_kitchen "create"
    current = registry
    uuid, clone = current.find { |id, _| id != SOURCE }
    original = clone.fetch("config")
    replacement = File.join(@root, "replacement.vbox")
    FileUtils.cp(original, replacement)
    clone["config"] = replacement
    File.write(@registry, JSON.generate(current))

    %w{create destroy}.each do |action|
      output, status = kitchen(action)
      refute status.success?, output
      assert_match(/Could not verify the Kitchen-managed VirtualBox VM/, output)
    end
    assert_equal "running", registry.fetch(uuid).fetch("state")
    assert File.file?(original)
    assert File.file?(replacement)
  end

  def test_destroy_preserves_a_replacement_clone_configuration
    configure_linked_clone
    assert_kitchen "create"
    _, clone = registry.find { |id, _| id != SOURCE }
    config = clone.fetch("config")
    File.rename(config, "#{config}.original")
    File.write(config, "replacement configuration")

    assert_kitchen "destroy"
    assert_equal "replacement configuration", File.read(config)
    assert_equal "original clone configuration", File.read("#{config}.original")
  end

  def test_converge_and_destroy_a_linked_clone_without_deleting_shared_media
    source = configure_linked_clone
    configure_clone_network
    root_alias = File.join(@root, "alias")
    File.symlink(@root, root_alias)
    File.open(@configuration, "a") { |file| file.puts "kitchen:\n  kitchen_root: #{root_alias}" }
    assert_match(%r{ip -4 address replace 192[.]0[.]2[.]31/24}, assert_kitchen("converge"))
    assert_kitchen "create"
    assert_clone_network
    uuid, clone = registry.find { |id, _| id != SOURCE }
    assert_equal "clean template", clone.fetch("linked_snapshot")
    assert_equal "running", clone.fetch("state")
    disks = File.join(@root, "disks.json")
    inventory = JSON.parse(File.read(disks))
    assert_equal [SOURCE, uuid], inventory.keys
    disk_path, parent = inventory.fetch(uuid)
    aliased_path = File.join(root_alias, disk_path.delete_prefix("#{File.realpath(@root)}/"))
    File.write(disks, JSON.generate(inventory.merge(uuid => [aliased_path, parent])))
    File.write(File.join(@root, "fail_unregister_once"), "")
    output, status = kitchen("destroy")
    refute status.success?, output
    assert_match(/simulated unregister failure/, output)
    assert_equal({ SOURCE => source }, registry)
    assert_equal [SOURCE, uuid], JSON.parse(File.read(disks)).keys
    assert File.directory?(File.join(@root, ".kitchen", "virtualbox-#{uuid}"))

    File.write(File.join(@root, "fail_close_once"), "")
    output, status = kitchen("destroy")
    refute status.success?, output
    assert_match(/simulated disk close failure/, output)
    assert_kitchen "destroy"
    assert_equal({ SOURCE => source }, registry)
    assert_equal [SOURCE], JSON.parse(File.read(disks)).keys
    refute File.exist?(File.join(@root, ".kitchen", "virtualbox-#{uuid}"))
  end

  def test_destroy_preserves_an_unrelated_disk_inside_the_instance_directory
    configure_linked_clone
    assert_kitchen "create"
    uuid, = registry.find { |id, _| id != SOURCE }
    directory = File.join(@root, ".kitchen", "virtualbox-#{uuid}")
    unrelated = File.join(directory, "unrelated.vdi")
    File.write(unrelated, "unrelated")
    unregistered = File.join(directory, "offline.vmdk")
    File.write(unregistered, "offline")
    disks = File.join(@root, "disks.json")
    inventory = JSON.parse(File.read(disks))
    inventory[FOREIGN] = [unrelated, "base"]
    File.write(disks, JSON.generate(inventory))
    File.write(File.join(@root, "close_on_unregister"), "")

    assert_kitchen "destroy"
    assert_equal "unrelated", File.read(unrelated)
    assert_equal "offline", File.read(unregistered)
    assert_equal inventory.except(uuid), JSON.parse(File.read(disks))
    refute File.exist?(inventory.fetch(uuid).first)
  end

  def test_destroy_refuses_to_delete_a_disk_if_its_parent_chain_changed
    configure_linked_clone
    assert_kitchen "create"
    uuid, = registry.find { |id, _| id != SOURCE }
    disks = File.join(@root, "disks.json")
    inventory = JSON.parse(File.read(disks))
    changed = inventory.merge(uuid => [inventory.fetch(uuid).first, "base"])
    File.write(disks, JSON.generate(changed))

    output, status = kitchen("destroy")
    refute status.success?, output
    assert_match(/parent chain changed/, output)
    assert File.exist?(inventory.fetch(uuid).first)
    File.write(disks, JSON.generate(inventory))
    assert_kitchen "destroy"
  end

  def test_retry_requires_the_original_source_and_snapshot_until_destroy
    configure_linked_clone
    original = File.read(@configuration)
    File.write(File.join(@root, "fail_clone_once"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated clone failure/, output)

    [original.sub("Disposable source", SOURCE), original.sub(/^  source_snapshot:.*\n/, "")].each do |configuration|
      File.write(@configuration, configuration)
      output, status = kitchen("create")
      refute status.success?, output
      assert_match(/Run kitchen destroy/, output)
    end
    assert_kitchen "destroy"
    assert_equal [SOURCE], registry.keys
  end

  def test_snapshot_requires_a_registered_source
    File.write(@configuration, File.read(@configuration).sub(
      "source_vm: Disposable source", "source_snapshot: clean template"
    ))
    before = registry

    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/source_snapshot.*with driver.source_vm and without driver.box/, output)
    assert_equal before, registry
  end

  def test_partial_clone_files_are_preserved_and_reported
    File.write(File.join(@root, "fail_before_registration"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated pre-registration failure/, output)

    %w{create destroy}.each do |action|
      output, status = kitchen(action)
      refute status.success?, output
      assert_match(/left files before registering the clone/, output)
    end
    paths = Dir.glob(File.join(@root, ".kitchen", "virtualbox-*", "unverified.vdi"))
    assert_equal 1, paths.length
    assert_equal "unverified media", File.read(paths.first)
    assert_equal [SOURCE], registry.keys
  end

  def test_retry_recovers_a_clone_registered_before_the_command_failed
    File.write(@configuration, File.read(@configuration).sub("source_vm: Disposable source", "source_vm: #{SOURCE}"))
    File.write(File.join(@root, "fail_clone_once"), "")
    output, status = kitchen("create")
    refute status.success?, output
    assert_match(/simulated clone failure/, output)
    uuid, vm = registry.find { |id, _| id != SOURCE }
    assert_equal "poweroff", vm.fetch("state")
    assert_kitchen "create"
    assert_equal [SOURCE, uuid], registry.keys
    assert_equal "running", registry.fetch(uuid).fetch("state")
    assert_kitchen "destroy"
    assert_equal [SOURCE], registry.keys
  end

  private

  def configure_linked_clone
    File.write(@configuration, File.read(@configuration).sub(
      "source_vm: Disposable source", "source_vm: Disposable source\n  source_snapshot: clean template"
    ))
    source_config = File.join(@root, "source.vbox")
    snapshot_uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    File.write(source_config, <<~XML)
      <VirtualBox xmlns="http://www.virtualbox.org/">
        <Machine>
          <Snapshot uuid="{#{snapshot_uuid}}" name="clean template">
            <Hardware><StorageControllers><StorageController name="SATA Controller">
              <AttachedDevice type="HardDisk" port="0" device="0"><Image uuid="{#{SOURCE}}"/></AttachedDevice>
            </StorageController></StorageControllers></Hardware>
          </Snapshot>
        </Machine>
      </VirtualBox>
    XML
    source = registry.fetch(SOURCE).merge("snapshot" => "clean template", "snapshot_uuid" => snapshot_uuid,
      "config" => source_config, "nic3" => "hostonly")
    File.write(@registry, JSON.generate(SOURCE => source))
    source_disk = File.join(@root, "source.vmdk")
    File.write(source_disk, "")
    File.write(File.join(@root, "disks.json"), JSON.generate(SOURCE => [source_disk, "base"]))
    source
  end

  def configure_clone_network
    @forward_port = TCPServer.open("127.0.0.1", 0) { |socket| socket.addr[1] }
    settings = <<~YAML
      insert_key: false
      cpus: 2
      memory: 2048
      port_forward:
        host_port: #{@forward_port}
        guest_port: 8080
      private_network: clone-test
      private_address: 192.0.2.31/24
    YAML
    File.write(@configuration, File.read(@configuration).sub("  insert_key: false\n", settings.lines.map { |line| "  #{line}" }.join))
  end

  def assert_clone_network
    clone = registry.find { |id, _| id != SOURCE }.last
    assert_equal %w{intnet clone-test none 2 2048}, clone.values_at("nic2", "intnet2", "nic3", "cpus", "memory")
    refute clone.key?("forwarding1")
    forwards = clone.fetch("forwards")
    assert_equal 2, forwards.length
    ssh, forward = forwards
    assert_match(/\Akitchen-ssh,tcp,127[.]0[.]0[.]1,\d+,,22\z/, ssh)
    assert_equal "kitchen-forward,tcp,127.0.0.1,#{@forward_port},,8080", forward
  end

  def source_state(state)
    File.write(@registry, JSON.generate(SOURCE => { "name" => "Disposable source", "state" => state }))
  end

  def registry
    JSON.parse(File.read(@registry))
  end

  def kitchen(action)
    output, status = Open3.capture2e({ "VBOX_TEST_REGISTRY" => @registry }, RbConfig.ruby,
      "-I", File.expand_path("../lib", __dir__), Gem.bin_path("test-kitchen", "kitchen"),
      action, "default-virtualbox", chdir: @root)
    log = File.join(@root, ".kitchen", "logs", "default-virtualbox.log")
    output += File.read(log) if !status.success? && File.file?(log)
    [output, status]
  end

  def assert_kitchen(action)
    output, status = kitchen(action)
    assert status.success?, output
    output
  end
end

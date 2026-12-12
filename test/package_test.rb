# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "minitest/autorun"
require "etc"
require "open3"
require "kitchen/driver/virtualbox"

class PackageTest < Minitest::Test
  TOKEN = "61c7f507-dfd3-4576-a70a-864ac23de492".freeze
  CLONE_DISK = "53921a72-6fe4-44ae-90cc-69e302938ddb".freeze
  ED25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPUYYLlm5g+B8UeI8gSKl1VQwENszGyjUPZpP8bOtfLI".freeze
  OPERATOR_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID9N6FajZEIJej12HU+pBwvDErihyb6/8P/wcgRKmM9n".freeze
  Instance = Struct.new(:name, :logger, :transport, :state_path)

  def setup
    @root = File.realpath(Dir.mktmpdir)
    @vm_dir = File.join(@root, ".kitchen", "virtualbox-#{TOKEN}")
    FileUtils.mkdir_p(@vm_dir)
    @driver = Kitchen::Driver::Virtualbox.new(kitchen_root: @root, vboxmanage: "/usr/bin/false")
    @driver.finalize_config!(Instance.new("source", Logger.new(File::NULL), {}, File.join(@root, ".kitchen", "source.yml")))
    @state = { virtualbox_token: TOKEN, virtualbox_uuid: TOKEN, virtualbox_name: "source" }
    @disk = File.join(@vm_dir, "source.vdi")
    File.write(@disk, "source disk")
    @media_id = SecureRandom.uuid
    @state[:virtualbox_media_identities] = { @media_id.to_sym => [@disk, File.stat(@disk).dev, File.stat(@disk).ino] }
    @history = File.join(@vm_dir, "no-kitchen-key")
    File.write(@history, TOKEN)
    Kitchen::StateFile.new(@root, "source").write(@state)
    @output = File.join(@root, "source.box")
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_refuses_an_instance_with_a_recorded_kitchen_key
    %i{virtualbox_generated_key virtualbox_key_injected}.each do |flag|
      assert_refused(@state.merge(flag => true), /Cannot safely remove the Kitchen-injected SSH key/)
    end
    refute_path_exists(@output)
  end

  def test_refuses_a_legacy_instance_with_a_local_kitchen_key
    File.write(File.join(@vm_dir, "ssh_key"), "")
    assert_refused(@state, /Cannot safely remove the Kitchen-injected SSH key/)
    refute_path_exists(@output)
  end

  def test_refuses_missing_or_mismatched_key_history
    File.delete(@history)
    assert_refused(@state, /Cannot safely remove the Kitchen-injected SSH key/)
    File.write(@history, SecureRandom.uuid)
    assert_refused(@state, /Cannot safely remove the Kitchen-injected SSH key/)
  end

  def test_failed_key_injection_records_the_possible_authorized_key_before_touching_the_guest
    history = @history
    @driver.define_singleton_method(:run_guest_shell) do |uuid, user, args, _|
      next "/home/vagrant\n" if args.fetch(2) == "kitchen-key-home"

      key = args.last.split.take(2).join(" ")
      expected = { "version" => 1, "uuid" => uuid, "keys" => [[user, "/home/vagrant", key]] }
      raise "Bootstrap was not recorded" unless JSON.parse(File.read(history)) == expected

      raise Kitchen::ActionFailed, "Guest control failed"
    end

    error = assert_raises(Kitchen::ActionFailed) { @driver.send(:configure_ssh, TOKEN, @state) }
    assert_equal("Guest control failed", error.message)
    assert_match(/\Assh-ed25519 /, JSON.parse(File.read(@history)).fetch("keys").first.last)
  end

  def test_bootstrap_retry_after_a_failed_home_probe_records_the_key
    fail_probe = true
    @driver.define_singleton_method(:run_guest_shell) do |*|
      raise Kitchen::ActionFailed, "Guest Additions unavailable" if fail_probe

      "/home/vagrant\n"
    end
    assert_raises(Kitchen::ActionFailed) { @driver.send(:configure_ssh, TOKEN, @state) }
    fail_probe = false
    recovered = Kitchen::StateFile.new(@root, "source").read
    @driver.send(:configure_ssh, TOKEN, recovered)
    assert_equal("vagrant", @driver.send(:export_key_history, recovered).first.first)
  end

  def test_tracks_every_bootstrap_account_even_when_credentials_change
    home = "/custom home"
    @driver.define_singleton_method(:run_guest_shell) do |_, user, args, _|
      next "#{home}/#{user}\n" if args.fetch(2) == "kitchen-key-home"
    end

    @driver.send(:configure_ssh, TOKEN, @state)
    @driver.instance.transport[:username] = "deploy"
    @driver.send(:configure_ssh, TOKEN, @state)
    @driver.instance.transport[:ssh_key] = "/operator/key"
    @driver.send(:configure_ssh, TOKEN, @state)

    history = JSON.parse(File.read(@history)).fetch("keys")
    assert_equal([["vagrant", "#{home}/vagrant"], ["deploy", "#{home}/deploy"]], history.map { |entry| entry.take(2) })
    assert_equal(1, history.map(&:last).uniq.size)
    assert_match(/\Assh-ed25519 /, history.first.last)
    refute(@state.key?(:ssh_key))
  end

  def test_packages_a_verified_copy_and_preserves_operator_key_bytes
    options = 'from="10.0.0.1",command="echo \"quoted command\""'
    unusual_key = ED25519.sub("Llm", "Ll\fm")
    source_keys = <<~KEYS + "\t#{OPERATOR_KEY} no final newline"
      # #{ED25519} is a comment
      #{OPERATOR_KEY} #{ED25519} is an operator key comment
      #{ED25519} changed generated key comment
      #{options} #{ED25519} with options
      #{ED25519}\r
      #{unusual_key}
    KEYS
    expected_keys = source_keys.lines.values_at(0, 1, 6).join
    mock_key_export(source_keys: source_keys)

    assert_equal(@output, @driver.package(@state))
    assert_equal(expected_keys, IO.popen(["/usr/bin/tar", "-xOf", @output, "disk.vmdk"], &:read))
    assert_equal(source_keys, File.binread(File.join(@vm_dir, "source.vdi")))
    assert_empty(Dir.glob(File.join(@vm_dir, "package-export-*")))
  end

  def test_packages_a_copy_with_the_generated_key_already_absent
    mock_key_export(source_keys: nil)

    assert_equal(@output, @driver.package(@state))
    refute_path_exists(File.join(@guest_home, ".ssh", "authorized_keys"))
  end

  def test_refuses_guest_control_without_verified_output_and_cleans_up_copy
    mock_key_export(source_keys: "#{ED25519}\n", guest_result: "")

    assert_refused(@state, /Could not verify the Kitchen-generated SSH key/)
    assert_empty(Dir.glob(File.join(@vm_dir, "package-export-*")))
    refute_path_exists(@output)
  end

  def test_refuses_global_and_per_vm_internal_overrides_before_boot
    %i{global copy}.each do |scope|
      mock_key_export(source_keys: nil, extra_data: { scope => "Clé : VBoxInternal/Devices/override, Valeur : activé\n" })

      assert_refused(@state, /Remove VirtualBox VBoxInternal overrides/)
      assert_empty(Dir.glob(File.join(@vm_dir, "package-export-*")))
      refute_path_exists(@output)
    end
  end

  def test_refuses_when_generated_key_points_to_a_symlink
    mock_key_export(source_keys: nil)
    FileUtils.mkdir_p(File.join(@guest_home, ".ssh"))
    operator_file = File.join(@root, "operator-keys")
    File.write(operator_file, "#{OPERATOR_KEY}\n#{ED25519}\n")
    File.symlink(operator_file, File.join(@guest_home, ".ssh", "authorized_keys"))

    assert_refused(@state, /guest command failed/)
    assert_equal("#{OPERATOR_KEY}\n#{ED25519}\n", File.read(operator_file))
    assert_empty(Dir.glob(File.join(@vm_dir, "package-export-*")))
    refute_path_exists(@output)
  end

  def test_refuses_publication_and_records_a_copy_when_cleanup_fails
    mock_key_export(source_keys: nil, cleanup_failure: true)

    assert_refused(@state, /Could not clean up VirtualBox export copy/)
    assert_equal(1, Dir.glob(File.join(@vm_dir, "package-export-*")).size)
    assert_refused(@state, /remove the previous VirtualBox export copy/)
    error = assert_raises(Kitchen::ActionFailed) { @driver.destroy(@state) }
    assert_match(/package-export-/, error.message)
    assert_path_exists(@history)
    refute_path_exists(@output)
  end

  def test_refuses_to_export_or_delete_replaced_copy_media
    %w{modifyvm controlvm export}.each do |operation|
      mock_key_export(source_keys: "#{ED25519}\n#{OPERATOR_KEY}\n")
      provider = @driver.method(:vbox)
      calls = []
      @driver.define_singleton_method(:vbox) do |*args|
        calls << args.first
        provider.call(*args).tap do
          if args.first == operation && calls.count(operation) == 1
            disk = vm_info(args[1]).fetch('"SATA-0-0"')
            File.write("#{disk}.new", "replacement")
            File.rename("#{disk}.new", disk)
          end
        end
      end
      assert_refused(@state, /export copy.*disk/i)
      refute_includes calls, "unregistervm"
      refute_includes calls, "startvm" if operation == "modifyvm"
      refute_includes calls, "export" unless operation == "export"
      refute_path_exists(@output)
      copy = Dir.glob(File.join(@vm_dir, "package-export-*")).fetch(0)
      assert_equal("replacement", File.read(File.join(copy, "clone.vdi")))
      FileUtils.remove_entry_secure(copy)
    end
  end

  def test_preserves_unverified_files_after_the_copy_disappears
    mock_key_export(source_keys: "#{ED25519}\n#{OPERATOR_KEY}\n")
    provider = @driver.method(:vbox)
    disappeared = false
    @driver.define_singleton_method(:vbox) do |*args|
      if disappeared && args.first == "list"
        next args.last == "vms" ? %("source" {#{PackageTest::TOKEN}}\n) : ""
      end

      provider.call(*args).tap do
        if args.first == "export"
          disk = vm_info(args[1]).fetch('"SATA-0-0"')
          File.write("#{disk}.new", "unowned")
          File.rename("#{disk}.new", disk)
          disappeared = true
        end
      end
    end

    assert_refused(@state, /Could not clean up VirtualBox export copy/)
    disk = Dir.glob(File.join(@vm_dir, "package-export-*", "clone.vdi")).fetch(0)
    assert_equal("unowned", File.read(disk))
    refute_path_exists(@output)
  end

  def test_refuses_a_replacement_disk_or_missing_ownership
    mock_export { |appliance| write_appliance(appliance) }
    File.write("#{@disk}.replacement", "unrelated data")
    File.rename("#{@disk}.replacement", @disk)
    assert_refused(@state, /disk ownership/)
    assert_equal("unrelated data", File.read(@disk))
    @state.delete(:virtualbox_media_identities)
    Kitchen::StateFile.new(@root, "source").write(@state)
    assert_refused(@state, /disk ownership/)
    refute_path_exists(@output)
  end

  def test_refuses_a_different_medium_at_the_recorded_path
    @media_id = SecureRandom.uuid
    mock_export { |appliance| write_appliance(appliance) }

    assert_refused(@state, /disk ownership/)
    refute_path_exists(@output)
  end

  def test_rechecks_disk_identity_after_tar
    mock_export { |appliance| write_appliance(appliance) }
    disk = @disk
    command = @driver.method(:command)
    @driver.define_singleton_method(:command) do |*args|
      command.call(*args).tap do
        if args.first == "/usr/bin/tar"
          File.write("#{disk}.replacement", "replacement")
          File.rename("#{disk}.replacement", disk)
        end
      end
    end

    assert_refused(@state, /disk ownership/)
    refute_path_exists(@output)
  end

  def test_replacement_vm_records_its_own_bootstrap_history
    @state.merge!(virtualbox_key_injected: true, virtualbox_generated_key: true,
      virtualbox_generated_key_user: true, ssh_key: "old key", username: "old user")
    @driver.send(:reset_missing_vm, @state)
    refute(@state.key?(:ssh_key))
    refute(@state.key?(:username))
    uuid = SecureRandom.uuid
    @state[:virtualbox_uuid] = uuid
    FileUtils.mkdir_p(@driver.send(:vm_directory, @state))
    @driver.send(:record_clean_key_history, @state, uuid)
    @driver.define_singleton_method(:run_guest_shell) { |*| "/home/vagrant\n" }
    @driver.send(:configure_ssh, uuid, @state)
    entries = @driver.send(:export_key_history, @state)
    assert_equal([%w{vagrant /home/vagrant}], entries.map { |entry| entry.take(2) })
  end

  def test_interrupted_key_write_is_never_retried_on_the_damaged_copy
    mock_key_export(source_keys: "#{ED25519}\n#{OPERATOR_KEY}\n")
    @driver.singleton_class.remove_method(:run_guest_shell)
    provider = @driver.method(:vbox)
    home = @guest_home
    writes = 0
    @driver.define_singleton_method(:vbox) do |*args|
      next provider.call(*args) unless args.first == "guestcontrol"

      script = args.drop(args.index("--") + 1)
      if script.fetch(2) == "kitchen-key-export"
        writes += 1
        script[1] = "cat() { printf partial; return 1; }\n" + script.fetch(1) if writes == 1
      end
      output, status = Open3.capture2e({ "HOME" => home }, "/bin/sh", *script)
      raise Kitchen::ActionFailed, "interrupted write" unless status.success?

      output
    end

    assert_refused(@state, /interrupted write/)
    assert_equal(1, writes)
    refute_path_exists(@output)
    assert_empty(Dir.glob(File.join(@vm_dir, "package-export-*")))

    mock_key_export(source_keys: File.read(@disk))
    assert_equal(@output, @driver.package(@state))
    assert_equal("#{OPERATOR_KEY}\n", IO.popen(["/usr/bin/tar", "-xOf", @output, "disk.vmdk"], &:read))
  end

  def test_refuses_copy_with_generated_host_keys
    mock_key_export(source_keys: "#{ED25519}\n#{OPERATOR_KEY}\n")
    File.write(File.join(@guest_home, "ssh_host_ed25519_key"), "host identity")
    assert_refused(@state, /SSH host keys/)
    refute_path_exists(@output)
  end

  def test_refuses_vmdk_before_export
    mock_export(disk_name: "source.vmdk")
    assert_refused(@state, /requires standalone VDI disks/)
  end

  def test_refuses_a_disk_attached_to_another_vm_before_export
    mock_export(extra_medium_info: "             other (UUID: #{SecureRandom.uuid})\n")
    assert_refused(@state, /requires standalone VDI disks/)
  end

  def test_publishes_a_complete_box_and_preserves_it_on_retry
    mock_export { |appliance| write_appliance(appliance) }

    assert_equal(@output, @driver.package(@state))
    assert_equal(%w{box.ovf disk.vmdk metadata.json}, IO.popen(["/usr/bin/tar", "-tf", @output], &:read).lines.map(&:chomp).sort)
    assert_equal(0o600, File.stat(@output).mode & 0o777)
    original = File.binread(@output)
    assert_refused(@state, /Package already exists/)
    assert_equal(original, File.binread(@output))
  end

  def test_preserves_a_box_published_during_export
    mock_export do |appliance|
      write_appliance(appliance)
      File.write(@output, "concurrent box")
    end

    assert_refused(@state, /Package already exists/)
    assert_equal("concurrent box", File.read(@output))
    assert_empty(Dir.glob(File.join(@root, ".virtualbox-package-*")))
  end

  def test_records_the_virtual_machine_architecture_with_shared_packaging
    skip "Requires Test Kitchen's shared package publisher" unless ENV["TEST_KITCHEN_PATH"] || defined?(Kitchen::Box::Package)

    assert(defined?(Kitchen::Box::Package), "Load the shared package publisher from the selected Test Kitchen")
    [
      ["ARM", nil, "arm64"],
      %w{x86 on amd64},
    ].each do |platform, long_mode, architecture|
      mock_export(platform: platform, long_mode: long_mode) { |appliance| write_appliance(appliance) }
      assert_equal(@output, @driver.package(@state))
      metadata = JSON.parse(IO.popen(["/usr/bin/tar", "-xOf", @output, "metadata.json"], &:read))
      assert_equal({ "provider" => "virtualbox", "architecture" => architecture }, metadata)
      File.delete(@output)
    end
  end

  def test_uses_legacy_metadata_for_an_unclassified_architecture
    mock_export(platform: "x86", long_mode: "off") { |appliance| write_appliance(appliance) }

    assert_equal(@output, @driver.package(@state))
    metadata = JSON.parse(IO.popen(["/usr/bin/tar", "-xOf", @output, "metadata.json"], &:read))
    assert_equal({ "provider" => "virtualbox" }, metadata)
  end

  def test_refuses_source_identity_changes_after_archive_creation
    mock_export { |appliance| write_appliance(appliance) }
    state_file = Kitchen::StateFile.new(@root, "source")
    changed_state = @state.merge(virtualbox_uuid: SecureRandom.uuid)
    command = @driver.method(:command)
    @driver.define_singleton_method(:command) do |*args, **options|
      command.call(*args, **options)
      state_file.write(changed_state) if args.first == "/usr/bin/tar"
    end

    assert_refused(@state, /VirtualBox instance changed while packaging it/)
    refute_path_exists(@output)
    assert_empty(Dir.glob(File.join(@root, ".{kitchen,virtualbox}-package-*")))
  end

  def test_preserves_existing_output
    File.write(@output, "existing box")
    assert_refused(@state, /Package already exists/)
    assert_equal("existing box", File.read(@output))
  end

  def test_refuses_an_export_with_a_missing_disk
    mock_export do |appliance|
      File.write(appliance, <<~XML)
        <Envelope xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/2">
          <References><File ovf:href="disk.vmdk"/></References>
        </Envelope>
      XML
    end

    assert_refused(@state, /VirtualBox export is missing disk or firmware data/)
    refute_path_exists(@output)
    assert_empty(Dir.glob(File.join(@root, ".virtualbox-package-*")))
  end

  def test_packages_bios_without_the_default_nvram_file
    nvram = File.join(@vm_dir, "source.nvram")
    mock_export(firmware: "BIOS", nvram: nvram) { |appliance| write_appliance(appliance) }

    assert_equal(@output, @driver.package(@state))
    refute_path_exists(nvram)
  end

  def test_refuses_missing_efi_or_non_default_nvram
    [
      ["EFI", File.join(@vm_dir, "source.nvram")],
      ["BIOS", File.join(@root, "external.nvram")],
    ].each do |firmware, nvram|
      mock_export(firmware: firmware, nvram: nvram)
      assert_refused(@state, /Package requires VM-owned disks/)
      refute_path_exists(@output)
    end
  end

  def test_refuses_a_dangling_symlink_at_the_default_bios_nvram_path
    nvram = File.join(@vm_dir, "source.nvram")
    File.symlink(File.join(@root, "missing.nvram"), nvram)
    mock_export(firmware: "BIOS", nvram: nvram)

    assert_refused(@state, /Package requires VM-owned disks/)
    refute_path_exists(@output)
  end

  def test_refuses_host_bound_settings_in_the_export
    hardware = nil
    mock_export { |appliance| write_appliance(appliance, hardware: hardware) }
    {
      "serial port" => '<UART><Port enabled="false" hostMode="RawFile" path="/tmp/serial.log"/></UART>',
      "external TPM" => '<TrustedPlatformModule type="Swtpm" location="/tmp/tpm.sock"/>',
      "host TPM" => '<TrustedPlatformModule type="Host" location=""/>',
      "firmware logo" => '<Firmware><Logo imagePath="/tmp/logo.bmp"/></Firmware>',
    }.each do |setting, configuration|
      hardware = configuration
      assert_refused(@state, /Remove .*#{setting}.* before packaging/)
      refute_path_exists(@output)
      assert_empty(Dir.glob(File.join(@root, ".virtualbox-package-*")))
    end
  end

  def test_accepts_portable_hardware_in_the_export
    hardware = <<~XML
      <TrustedPlatformModule type="v2_0" location=""/>
      <UART><Port enabled="true" hostMode="Disconnected"/></UART>
      <Firmware><Logo fadeIn="false"/></Firmware>
    XML
    mock_export { |appliance| write_appliance(appliance, hardware: hardware) }

    assert_equal(@output, @driver.package(@state))
  end

  def test_removes_source_nat_forwards_and_remote_display_credential_paths
    hardware = <<~XML
      <Network>
        <Adapter slot="0" enabled="true">
          <NAT localhost-reachable="true">
            <Forwarding name="kitchen-ssh" proto="1" hostip="127.0.0.1" hostport="2222" guestport="22"/>
            <Forwarding name="kitchen-forward" proto="1" hostport="8080" guestport="80"/>
          </NAT>
        </Adapter>
        <Adapter slot="1">
          <DisabledModes><NAT><Forwarding name="inactive" proto="0" hostport="5353" guestport="53"/></NAT></DisabledModes>
        </Adapter>
      </Network>
      <RemoteDisplay enabled="true">
        <VRDEProperties>
          <Property name="Security/Method" value="TLS"/>
          <Property name="Security/ServerCertificate" value="/tmp/server.pem"/>
          <Property name="Security/ServerPrivateKey" value="/tmp/server-key.pem"/>
          <Property name="Security/CACertificate" value="C:\\certs\\ca.pem"/>
        </VRDEProperties>
      </RemoteDisplay>
    XML
    mock_export(before_import: lambda { |appliance| assert_portable_export(File.read(appliance)) }) do |appliance|
      write_appliance(appliance, hardware: hardware)
    end

    assert_equal(@output, @driver.package(@state))
    assert_portable_export(IO.popen(["/usr/bin/tar", "-xOf", @output, "box.ovf"], &:read))
  end

  def test_refuses_core_without_publication_lock_before_any_provider_access
    @driver.define_singleton_method(:state_file) { Object.new }
    error = assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
    assert_match(/publication locking/, error.message)
  end

  def test_doctor_delegates_registry_selection_to_kitchen
    driver = Kitchen::Driver::Virtualbox.new(box_registry: "https://boxes.example.org", box: { name: "team/ubuntu", version: "1.2.3" })
    driver.finalize_config!(@driver.instance)
    calls = []
    driver.define_singleton_method(:validate_catalog_box) { |provider| calls << provider }
    driver.send(:validate_box)
    assert_equal(["virtualbox"], calls)
  end

  def test_publication_requires_a_completed_verification_of_this_session_and_a_sealed_guest
    skip "Requires Core publication locking" unless Kitchen::StateFile.method_defined?(:with_publication_lock)

    prepare_publication
    file = Kitchen::StateFile.new(@root, "source")
    invalid = [{ last_action: "setup" }, { last_error: "failure" }, { last_action_id: nil }, { verification_in_progress: true },
               { publication_cleanup_pending: true }, { virtualbox_restore_pending: true }]
    invalid.each do |change|
      file.write(@state.merge(change))
      error = assert_raises(Kitchen::ActionFailed) { @driver.publish(file.read) }
      assert_match(/verify successfully/, error.message)
    end
    file.write(@state.merge(instance_session_id: SecureRandom.uuid))
    assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
    file.write(@state)
    @power = "running"
    error = assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
    assert_match(/shut it down/, error.message)
    @power = "poweroff"
    File.write(@history, TOKEN)
    error = assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
    assert_match(/Kitchen-generated SSH/, error.message)
    assert_equal(@state, file.read)
  end

  def test_publication_does_not_hide_unexpected_ssh_cleanup_errors
    skip "Requires Core publication locking" unless Kitchen::StateFile.method_defined?(:with_publication_lock)

    prepare_publication
    @driver.instance.transport.define_singleton_method(:cleanup!) { raise Kitchen::ActionFailed, "unexpected failure" }
    error = assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
    assert_equal("unexpected failure", error.message)
  end

  def test_publication_requires_explicit_registry_credentials_and_exact_coordinates
    skip "Requires the shared Cinc Boxes client" unless shared_client? && Kitchen::StateFile.method_defined?(:with_publication_lock)

    token = ENV.delete("KITCHEN_CINC_BOXES_TOKEN")
    begin
      prepare_publication
      error = assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
      assert_match(/KITCHEN_CINC_BOXES_TOKEN/, error.message)
      ENV["KITCHEN_CINC_BOXES_TOKEN"] = "disposable"
      registry = @driver.send(:publication_registry, "amd64")
      assert_equal(["https://boxes.example.org", "team/ubuntu", "1.2.3", "virtualbox", "amd64"], registry.coordinates)
      [{ publish_url: nil }, { publish_url: "http://example.org" }, { publish_box: "ubuntu" }, { publish_version: "latest" }].each do |invalid|
        prepare_publication(**invalid)
        assert_raises(Kitchen::ActionFailed) { @driver.publish(@state) }
      end
      assert_empty(Dir.glob(File.join(@vm_dir, "publish-*")))
    ensure
      ENV["KITCHEN_CINC_BOXES_TOKEN"] = token
    end
  end

  def test_publication_uploads_the_sanitised_copy_and_preserves_local_export_and_source
    skip "Requires shared packaging and atomic checkpoints" unless Kitchen::StateFile.method_defined?(:with_publication_lock)

    prepare_publication
    File.write(@output, "previous snapshot")
    registry = Object.new
    registry.define_singleton_method(:coordinates) { ["https://boxes.example.org", "team/ubuntu", "1.2.3", "virtualbox", "arm64"] }
    registry.define_singleton_method(:release_key) { "a" * 64 }
    registry.define_singleton_method(:prepare) { |resume:| raise if resume; "unreleased" }
    test = self
    registry.define_singleton_method(:publish) do |archive, active:, checksum:|
      test.refute(active)
      test.assert_equal(Digest::SHA256.file(archive).hexdigest, checksum)
      test.assert_equal("#{OPERATOR_KEY}\n", IO.popen(["/usr/bin/tar", "-xOf", archive, "disk.vmdk"], &:read))
      metadata = JSON.parse(IO.popen(["/usr/bin/tar", "-xOf", archive, "metadata.json"], &:read))
      test.assert_equal({ "provider" => "virtualbox", "architecture" => "arm64" }, metadata)
      "https://boxes.example.org/api/v1/box/team/ubuntu"
    end
    @driver.define_singleton_method(:publication_registry) do |architecture|
      test.assert_equal("arm64", architecture)
      registry
    end

    assert_equal("https://boxes.example.org/api/v1/box/team/ubuntu", @driver.publish(@state))
    assert_equal("previous snapshot", File.read(@output))
    assert_equal("#{ED25519}\n#{OPERATOR_KEY}\n", File.read(@disk))
    assert_equal(@state, Kitchen::StateFile.new(@root, "source").read)
    assert_empty(Dir.glob(File.join(@vm_dir, "{publish-,package-export-}*")))
  end

  private

  def shared_client?
    require "kitchen/box/cinc_boxes"
    true
  rescue LoadError => e
    raise unless e.path == "kitchen/box/cinc_boxes"

    false
  end

  def prepare_publication(**overrides)
    settings = { kitchen_root: @root, vboxmanage: "/usr/bin/false", publish_url: "https://boxes.example.org",
                 publish_box: "team/ubuntu", publish_version: "1.2.3" }
    @driver = Kitchen::Driver::Virtualbox.new(settings.merge(overrides))
    file = Kitchen::StateFile.new(@root, "source")
    transport = { name: "ssh" }
    transport.define_singleton_method(:cleanup!) { raise Net::SSH::Disconnect, "guest shut down" }
    @driver.finalize_config!(Instance.new("source", Logger.new(File::NULL), transport, file.path))
    @state.merge!(virtualbox_name: "kitchen-source-#{TOKEN}", last_action: "verify", last_action_id: SecureRandom.uuid,
      instance_session_id: SecureRandom.uuid)
    file.write(@state)
    File.chmod(0o700, @vm_dir)
    mock_key_export(source_keys: "#{ED25519}\n#{OPERATOR_KEY}\n")
    original = @driver.method(:vbox)
    @power = "poweroff"
    power = -> { @power }
    @driver.define_singleton_method(:vbox) do |*args|
      result = original.call(*args)
      next result unless args.first(2) == ["showvminfo", PackageTest::TOKEN]

      result.sub('name="source"', %{name="kitchen-source-#{PackageTest::TOKEN}"})
        .sub('VMState="poweroff"', %{VMState="#{power.call}"}) + %{UUID="#{PackageTest::TOKEN}"\n}
    end
  end

  def mock_key_export(source_keys:, guest_result: nil, cleanup_failure: false, extra_data: {})
    @guest_home = File.join(@root, "guest home")
    user = Etc.getpwuid.name
    keys = File.join(@guest_home, ".ssh", "authorized_keys")
    FileUtils.mkdir_p(File.dirname(keys))
    File.write(keys, source_keys) if source_keys
    File.write(@history, JSON.generate(version: 1, uuid: TOKEN, keys: [[user, @guest_home, ED25519]]))
    mock_export { |appliance| write_appliance(appliance) }
    source = @driver.method(:vbox)
    source_disk = File.join(@vm_dir, "source.vdi")
    File.write(source_disk, source_keys.to_s)
    guest_home = @guest_home
    clone_info = { "VMState" => "poweroff", "nic1" => "nat", "nic2" => "intnet", "vrde" => "on",
                   "clipboard" => "bidirectional", "draganddrop" => "disabled", "usb" => "on", "ehci" => "off",
                   "xhci" => "off", "audio" => "none", "storagecontrollername0" => "SATA" }
    clone_disk = nil
    clone_uuid = nil
    clone_registered = false
    test = self
    @driver.define_singleton_method(:vbox) do |*args|
      case args
      in ["clonevm", PackageTest::TOKEN, "--mode", "machine", "--options", "KeepAllMACs,KeepHwUUIDs", "--name", name,
        "--uuid", uuid, "--basefolder", directory, "--register"]
        clone_uuid = uuid
        clone_registered = true
        clone_disk = File.join(directory, "clone.vdi")
        details = File.join(directory, "clone.vbox")
        FileUtils.cp(source_disk, clone_disk)
        File.write(details, "<VirtualBox><Machine><Hardware/></Machine></VirtualBox>")
        clone_info.merge!("name" => name, "UUID" => uuid, "CfgFile" => details,
          '"SATA-0-0"' => clone_disk, '"SATA-ImageUUID-0-0"' => CLONE_DISK)
      in ["list", "vms"]
        source.call(*args) + (clone_registered ? %("#{clone_info.fetch("name")}" {#{clone_uuid}}\n) : "")
      in ["list", "hdds"]
        source.call(*args) + (clone_registered ? "\nUUID: #{CLONE_DISK}\nParent UUID: base\nLocation: #{clone_disk}\n" : "")
      in ["showvminfo", target, *] if target == clone_uuid
        clone_info.map { |key, value| %{#{key}="#{value}"\n} }.join
      in ["showmediuminfo", "disk", disk] if disk == clone_disk
        "Parent UUID: base\nType: normal (base)\nStorage format: vdi\nIn use by VMs: clone (UUID: #{clone_uuid})\n"
      in ["getextradata", target, "enumerate"] if target == "global" || target == clone_uuid
        extra_data.fetch(target == "global" ? :global : :copy, "")
      in ["modifyvm", target, *options]
        test.assert_equal(clone_uuid, target)
        test.assert_equal("poweroff", clone_info["VMState"])
        keys_by_option = { "--clipboard-mode" => "clipboard", "--drag-and-drop" => "draganddrop", "--usb-ohci" => "usb",
                           "--usb-ehci" => "ehci", "--usb-xhci" => "xhci" }
        options.each_slice(2) { |option, value| clone_info[keys_by_option.fetch(option, option.delete_prefix("--"))] = value }
      in ["startvm", target, "--type", "headless"]
        test.assert_empty(extra_data, "The export copy must not boot with internal settings overrides")
        test.assert_equal(clone_uuid, target)
        test.assert_equal(%w{off disabled off none none}, clone_info.values_at("vrde", "clipboard", "usb", "nic1", "nic2"))
        clone_info["VMState"] = "running"
      in ["controlvm", target, operation] if %w{acpipowerbutton poweroff}.include?(operation)
        test.assert_equal(clone_uuid, target)
        clone_info["VMState"] = "poweroff"
      in ["export", target, "--output", appliance, "--ovf20"]
        test.assert_equal(clone_uuid, target, "Must export the scrubbed clone")
        test.assert_equal(%w{on bidirectional on nat intnet poweroff}, clone_info.values_at("vrde", "clipboard", "usb", "nic1", "nic2", "VMState"))
        test.send(:write_appliance, appliance, disk: File.exist?(keys) ? File.read(keys) : "empty guest disk")
      in ["unregistervm", target, "--delete"]
        test.assert_equal(clone_uuid, target)
        raise Kitchen::ActionFailed, "unregister failed" if cleanup_failure

        File.delete(clone_disk, clone_info.fetch("CfgFile"))
        clone_registered = false
      else
        source.call(*args)
      end
    end
    @driver.define_singleton_method(:run_guest_shell) do |target, account, args, failure, **_|
      test.assert_equal(clone_uuid, target)
      test.assert_equal(user, account)
      test.assert_equal(guest_home, args.fetch(4)) if args.length > 2
      next guest_result if guest_result

      args[1] = args.fetch(1).gsub("/etc/ssh", '"$HOME"')
      output, status = Open3.capture2e({ "HOME" => guest_home }, "/bin/sh", *args)
      raise Kitchen::ActionFailed, "#{failure}: guest command failed: #{output}" unless status.success?

      output
    end
  end

  def assert_portable_export(xml)
    refute_match(%r{Forwarding|Security/(?:ServerCertificate|ServerPrivateKey|CACertificate)}, xml)
    assert_includes(xml, "localhost-reachable=")
    assert_includes(xml, "Security/Method")
  end

  def write_appliance(appliance, hardware: "", disk: "exported disk")
    File.write(File.join(File.dirname(appliance), "disk.vmdk"), disk)
    File.write(appliance, <<~XML)
      <Envelope xmlns="http://schemas.dmtf.org/ovf/envelope/2"
                xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/2"
                xmlns:vbox="http://www.virtualbox.org/ovf/machine">
        <References><File ovf:href="disk.vmdk" ovf:size="#{disk.bytesize}"/></References>
        <VirtualSystem><vbox:Machine><Hardware>#{hardware}</Hardware></vbox:Machine></VirtualSystem>
      </Envelope>
    XML
  end

  def mock_export(disk_name: "source.vdi", extra_medium_info: "", before_import: nil, firmware: nil, nvram: nil,
    platform: "ARM", long_mode: nil, &export)
    disk = File.join(@vm_dir, disk_name)
    media_id = @media_id
    config = File.join(@vm_dir, "source.vbox")
    File.write(disk, "source disk")
    File.write(config, "source VM configuration")
    @driver.define_singleton_method(:vbox) do |*args|
      case args.first
      when "list"
        next "UUID: #{media_id}\nParent UUID: base\nLocation: #{disk}\n" if args.last == "hdds"

        %("source" {#{PackageTest::TOKEN}}\n)
      when "showvminfo"
        <<~INFO
          name="source"
          VMState="poweroff"
          platformArchitecture="#{platform}"
          longmode="#{long_mode}"
          CfgFile="#{config}"
          firmware="#{firmware}"
          NvramFile="#{nvram}"
          storagecontrollername0="SATA"
          "SATA-0-0"="#{disk}"
          "SATA-ImageUUID-0-0"="#{media_id}"
        INFO
      when "showmediuminfo"
        <<~INFO + extra_medium_info
          Parent UUID:    base
          Type:           normal (base)
          Storage format: vdi
          In use by VMs:  source (UUID: #{PackageTest::TOKEN})
        INFO
      when "export"
        export.call(args.fetch(3))
      when "import"
        raise "Expected a dry run" unless args.last == "--dry-run"

        before_import&.call(args.fetch(1))
      else
        raise "Unexpected VBoxManage command: #{args.inspect}"
      end
    end
  end

  def assert_refused(state, message)
    error = assert_raises(Kitchen::ActionFailed) { @driver.package(state) }
    assert_match(message, error.message)
  end
end

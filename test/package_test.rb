# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "minitest/autorun"
require "kitchen/driver/virtualbox"

class PackageTest < Minitest::Test
  TOKEN = "61c7f507-dfd3-4576-a70a-864ac23de492".freeze
  Instance = Struct.new(:name, :logger, :transport)

  def setup
    @root = Dir.mktmpdir
    @vm_dir = File.join(@root, ".kitchen", "virtualbox-#{TOKEN}")
    FileUtils.mkdir_p(@vm_dir)
    @driver = Kitchen::Driver::Virtualbox.new(kitchen_root: @root, vboxmanage: "/usr/bin/false")
    @driver.finalize_config!(Instance.new("source", Logger.new(File::NULL), {}))
    @state = { virtualbox_token: TOKEN, virtualbox_uuid: TOKEN, virtualbox_name: "source" }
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

  def test_failed_key_injection_invalidates_history_before_touching_the_guest
    history = @history
    @driver.define_singleton_method(:install_guest_key) do |*|
      raise "History still present" if File.exist?(history)

      raise Kitchen::ActionFailed, "Guest control failed"
    end

    error = assert_raises(Kitchen::ActionFailed) { @driver.send(:configure_ssh, TOKEN, @state) }
    assert_equal("Guest control failed", error.message)
    refute_path_exists(@history)
    assert_refused(@state.reject { |key, _| key == :virtualbox_key_injected }, /Cannot safely remove the Kitchen-injected SSH key/)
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

  private

  def assert_portable_export(xml)
    refute_match(%r{Forwarding|Security/(?:ServerCertificate|ServerPrivateKey|CACertificate)}, xml)
    assert_includes(xml, "localhost-reachable=")
    assert_includes(xml, "Security/Method")
  end

  def write_appliance(appliance, hardware: "")
    File.write(File.join(File.dirname(appliance), "disk.vmdk"), "exported disk")
    File.write(appliance, <<~XML)
      <Envelope xmlns="http://schemas.dmtf.org/ovf/envelope/2"
                xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/2"
                xmlns:vbox="http://www.virtualbox.org/ovf/machine">
        <References><File ovf:href="disk.vmdk" ovf:size="13"/></References>
        <VirtualSystem><vbox:Machine><Hardware>#{hardware}</Hardware></vbox:Machine></VirtualSystem>
      </Envelope>
    XML
  end

  def mock_export(disk_name: "source.vdi", extra_medium_info: "", before_import: nil, firmware: nil, nvram: nil,
    platform: "ARM", long_mode: nil, &export)
    disk = File.join(@vm_dir, disk_name)
    config = File.join(@vm_dir, "source.vbox")
    File.write(disk, "source disk")
    File.write(config, "source VM configuration")
    @driver.define_singleton_method(:vbox) do |*args|
      case args.first
      when "list"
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
          "SATA-ImageUUID-0-0"="#{PackageTest::TOKEN}"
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

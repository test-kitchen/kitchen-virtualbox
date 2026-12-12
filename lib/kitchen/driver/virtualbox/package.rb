# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "json" unless defined?(JSON)
require "rexml/document" unless defined?(REXML::Document)
require_relative "export_clone"

begin
  require "kitchen/box/package"
rescue LoadError => e
  raise unless e.path == "kitchen/box/package"
end

module Kitchen
  module Driver
    module VirtualboxPackage
      include VirtualboxExportClone

      def package(state)
        with_instance_lifecycle { package_stopped_vm(state) }
      end

      private

      def package_stopped_vm(state, output: nil, expected_architecture: nil)
        unless state[:virtualbox_token] && state[:virtualbox_uuid] && state[:virtualbox_name]
          raise ActionFailed, "Create the Kitchen instance before packaging it"
        end

        key_history = export_key_history(state)
        output ||= File.join(config[:kitchen_root], "#{instance.name}.box")
        raise ActionFailed, "Package already exists: #{output}" if File.exist?(output) || File.symlink?(output)

        uuid = registered_uuid(state)
        unless uuid
          raise ActionFailed, "Create the Kitchen instance before packaging it"
        end

        details = stopped_package_vm(uuid, state)
        directory = vm_directory(state)
        require_no_export_clone(directory)
        components, attachments = verify_package_source(uuid, state, key_history)
        architecture = package_architecture(details)
        if expected_architecture && (architecture != expected_architecture || key_history.empty? || !defined?(Box::Package))
          raise ActionFailed, "VirtualBox publication requires the checked architecture and SSH export copy"
        end

        verify = lambda do
          unless verify_package_source(uuid, state, key_history) == [components, attachments]
            raise ActionFailed, "VirtualBox media changed while packaging the instance"
          end
        end
        payload = ->(stage) { package_payload(uuid, directory, components, key_history, stage) }
        if defined?(Box::Package) && architecture
          Box::Package.new(output, provider: "virtualbox", architecture: architecture)
            .publish(runner: method(:command), before_publish: verify, &payload)
        else
          publish_legacy_package(output, verify, &payload)
        end
        info("Operator-installed SSH keys are preserved in this box.")
        info("Packaged #{instance.name} to #{output}")
        output
      rescue Errno::EEXIST
        raise ActionFailed, "Package already exists: #{output}"
      rescue SystemCallError, REXML::ParseException => e
        raise ActionFailed, "Could not package the VirtualBox VM: #{e.message}"
      end

      def package_architecture(details)
        case details["platformArchitecture"]
        when "ARM"
          "arm64"
        when "x86"
          "amd64" if details["longmode"] == "on"
        end
      end

      def publish_legacy_package(output, verify)
        Dir.mktmpdir(".virtualbox-package-", File.dirname(output)) do |stage|
          files = yield stage
          File.write(File.join(stage, "metadata.json"), JSON.generate(provider: "virtualbox"))
          archive = File.join(stage, "package.box")
          command("/usr/bin/tar", "-cf", archive, "-C", stage, "metadata.json", *files)
          File.chmod(0o600, archive)
          verify.call
          File.link(archive, output)
        end
      end

      def package_payload(uuid, directory, components, key_history, stage)
        return export_package_payload(uuid, stage, components) if key_history.empty?

        with_export_clone(uuid, directory, components, key_history) do |clone|
          export_package_payload(clone, stage, components)
        end
      end

      def export_package_payload(uuid, stage, components)
        appliance = File.join(stage, "box.ovf")
        vbox("export", uuid, "--output", appliance, "--ovf20")
        files = prepare_appliance(appliance, components)
        vbox("import", appliance, "--dry-run")
        ["box.ovf", *files]
      end

      def stopped_package_vm(uuid, state)
        details = vm_info(uuid)
        unless details["name"] == state[:virtualbox_name] && details["VMState"] == "poweroff"
          raise ActionFailed, "Shut down the managed VirtualBox VM before packaging it"
        end

        details
      end

      def verify_package_source(uuid, state, key_history)
        current = state_file.read
        unless current.values_at(:virtualbox_token, :virtualbox_uuid, :virtualbox_name) ==
            state.values_at(:virtualbox_token, :virtualbox_uuid, :virtualbox_name)
          raise ActionFailed, "VirtualBox instance changed while packaging it"
        end

        unless export_key_history(current) == key_history
          raise ActionFailed, "VirtualBox SSH key history changed while packaging the instance"
        end

        details = stopped_package_vm(uuid, current)
        components = package_components(uuid, vm_directory(current), details)
        owned = verified_owned_disks(current).merge(verified_relocated_disks(uuid, details, current))
        [components, package_disk_identities(details, owned)]
      end

      def package_disk_identities(details, inventory)
        package_disks(details).to_h do |slot, path|
          id = storage_disk_id(details, *slot)
          identity = disk_identity(path, single_link: true)
          unless identity && id && inventory[id] == path
            raise ActionFailed, "Could not verify VirtualBox disk ownership for #{path}"
          end

          [slot, [id, identity]]
        end
      end

      def package_disks(details)
        storage_slots(details).reject { |_, path| %w{none emptydrive}.include?(path) }
      end

      def package_components(uuid, directory, details)
        directory = File.realpath(directory)
        disks = package_disks(details).values
        config_file = details["CfgFile"]
        nvram = details["NvramFile"]
        # VirtualBox reports the default NVRAM path even for BIOS VMs without one.
        if config_file && details["firmware"] == "BIOS" && nvram == "#{config_file.delete_suffix(".vbox")}.nvram" &&
            !File.exist?(nvram) && !File.symlink?(nvram)
          nvram = nil
        end
        media = disks + [config_file, nvram].compact.reject(&:empty?)
        if disks.empty? || media.any? { |path| !File.file?(path) || !File.realpath(path).start_with?("#{directory}/") }
          raise ActionFailed, "Package requires VM-owned disks and no mounted optical media"
        end
        unless disks.uniq == disks && disks.all? { |path| standalone_package_disk?(path, uuid) }
          raise ActionFailed, "Package requires standalone VDI disks attached only to the source VM"
        end
        if details.keys.any? { |key| key.start_with?("SharedFolderName") }
          raise ActionFailed, "Remove VirtualBox shared folders before packaging the VM"
        end

        components = { ".vmdk" => disks.length }
        components[".nvram"] = 1 unless nvram.to_s.empty?
        components
      end

      def standalone_package_disk?(path, uuid)
        return false unless File.extname(path).downcase == ".vdi" && !File.symlink?(path) && File.stat(path).nlink == 1

        medium = vbox("showmediuminfo", "disk", path)
        medium.match?(/^Storage format:[ \t]+vdi$/i) &&
          medium.match?(/^Parent UUID:[ \t]+base$/) &&
          medium.match?(/^Type:[ \t]+normal(?: \(base\))?$/) &&
          !medium.match?(/^Child UUIDs?:/) &&
          medium.scan(/\(UUID: ([0-9a-f-]+)\)/i).flatten == [uuid]
      end

      def prepare_appliance(appliance, components)
        unless File.file?(appliance) && !File.symlink?(appliance)
          raise ActionFailed, "VirtualBox export did not produce a regular box.ovf"
        end

        document = REXML::Document.new(File.read(appliance))
        references = document.elements.to_a("/Envelope/References/File")
        files = references.map { |file| file.attributes["ovf:href"].to_s }
        valid = files.uniq == files && files.map { |file| File.extname(file) }.tally == components &&
          references.all? { |file| valid_export_file?(appliance, file) }
        raise ActionFailed, "VirtualBox export is missing disk or firmware data" unless valid

        machines = REXML::XPath.match(document, "//vbox:Machine", "vbox" => "http://www.virtualbox.org/ovf/machine")
        machines.each do |machine|
          refuse_host_bound_appliance_settings(machine)
          remove_host_network_settings(machine)
        end
        File.open(appliance, "w") { |file| document.write(file) }
        files
      end

      def refuse_host_bound_appliance_settings(machine)
        ports = machine.elements.to_a("Hardware/UART/Port")
        if ports.any? { |port| !port.attributes["path"].to_s.empty? || %w{RawFile HostPipe HostDevice TCP}.include?(port.attributes["hostMode"]) }
          raise ActionFailed, "Remove VirtualBox host-connected serial port settings before packaging the VM"
        end

        tpm = machine.elements["Hardware/TrustedPlatformModule"]
        if tpm && (%w{Host Swtpm}.include?(tpm.attributes["type"]) || !tpm.attributes["location"].to_s.empty?)
          raise ActionFailed, "Remove VirtualBox host TPM or external TPM settings before packaging the VM"
        end

        logos = machine.elements.to_a("Hardware/Firmware/Logo | Hardware/BIOS/Logo")
        if logos.any? { |logo| !logo.attributes["imagePath"].to_s.empty? }
          raise ActionFailed, "Remove the VirtualBox custom firmware logo before packaging the VM"
        end
      end

      def remove_host_network_settings(machine)
        machine.elements.each("Hardware/Network/Adapter//NAT/Forwarding", &:remove)
        credential_properties = %w{Security/ServerCertificate Security/ServerPrivateKey Security/CACertificate}
        machine.elements.each("Hardware/RemoteDisplay/VRDEProperties/Property") do |property|
          property.remove if credential_properties.include?(property.attributes["name"])
        end
      end

      def valid_export_file?(appliance, reference)
        filename = reference.attributes["ovf:href"]
        return false unless filename&.match?(/\A[\w.-]+\.(?:vmdk|nvram)\z/) && !filename.start_with?("-")

        path = File.join(File.dirname(appliance), filename)
        size = reference.attributes["ovf:size"]
        File.file?(path) && !File.symlink?(path) && File.size?(path) && (size.nil? || File.size(path).to_s == size)
      end
    end
  end
end

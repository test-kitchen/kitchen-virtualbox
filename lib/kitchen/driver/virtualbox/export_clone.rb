# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

module Kitchen
  module Driver
    module VirtualboxExportClone
      EXPORT_CLONE_PREFIX = "package-export-".freeze
      OFFLINE_EXPORT_SETTINGS = {
        "vrde" => ["--vrde", "off"],
        "clipboard" => ["--clipboard-mode", "disabled"],
        "draganddrop" => ["--drag-and-drop", "disabled"],
        "usb" => ["--usb-ohci", "off"],
        "ehci" => ["--usb-ehci", "off"],
        "xhci" => ["--usb-xhci", "off"],
        "audio_in" => ["--audio-in", "off"],
        "audio_out" => ["--audio-out", "off"],
      }.freeze
      private_constant :EXPORT_CLONE_PREFIX, :OFFLINE_EXPORT_SETTINGS

      private

      def require_no_export_clone(directory)
        pending = Dir.glob(File.join(directory, "#{EXPORT_CLONE_PREFIX}*"))
        return if pending.empty?

        raise ActionFailed, "Inspect and remove the previous VirtualBox export copy before retrying: #{pending.join(", ")}"
      end

      def with_export_clone(source, directory, components)
        uuid = SecureRandom.uuid
        name = "#{EXPORT_CLONE_PREFIX}#{uuid}"
        location = File.join(directory, name)
        Dir.mkdir(location, 0o700)
        File.open(directory, &:fsync)
        begin
          vbox("clonevm", source, "--mode", "machine", "--options", "KeepAllMACs,KeepHwUUIDs",
            "--name", name, "--uuid", uuid, "--basefolder", location, "--register")
          details = verify_export_clone(uuid, name, location, components)
          raise ActionFailed, "The VirtualBox export copy must be powered off" unless details["VMState"] == "poweroff"

          yield uuid, details
        ensure
          remove_export_clone(uuid, name, location, components)
        end
      end

      def verify_export_clone(uuid, name, location, components)
        details = vm_info(uuid)
        settings = details["CfgFile"]
        unless details.values_at("UUID", "name") == [uuid, name] && settings && !File.symlink?(settings) &&
            File.realpath(location) == location && inside_directory?(canonical_path(settings), location)
          raise ActionFailed, "Could not establish ownership of the VirtualBox export copy #{uuid}"
        end

        unless package_components(uuid, location, details) == components
          raise ActionFailed, "VirtualBox export copy does not have independent disks and firmware matching the source VM"
        end

        if REXML::XPath.first(REXML::Document.new(File.binread(settings)), "//Snapshot")
          raise ActionFailed, "The VirtualBox export copy contains a snapshot"
        end

        details
      end

      def remove_export_clone(uuid, name, location, components)
        if registered_vms.any? { |_, id| id == uuid }
          details = verify_export_clone(uuid, name, location, components)
          case details["VMState"]
          when "running", "paused", "stuck", "aborted"
            vbox("controlvm", uuid, "poweroff")
          when "saved"
            vbox("discardstate", uuid)
          end
          vbox("unregistervm", uuid, "--delete")
        end
        if registered_vms.any? { |_, id| id == uuid } || registered_disk_paths.any? { |path| inside_directory?(path, location) }
          raise ActionFailed, "VirtualBox still has resources registered for the export copy"
        end

        FileUtils.remove_entry_secure(location) if File.exist?(location)
      rescue ActionFailed, SystemCallError, REXML::ParseException => e
        raise ActionFailed, "Could not clean up VirtualBox export copy #{uuid} in #{location}. Inspect it before retrying. #{e.message}"
      end

      def scrub_export_clone(uuid, details, entries)
        verify_export_boot_settings(details)
        offline = OFFLINE_EXPORT_SETTINGS.reject { |key, _| key.start_with?("audio_") && details["audio"] == "none" }
        adapters = details.select { |key, _| key.match?(/\Anic\d+\z/) }
        adapters.each do |key, type|
          offline[key] = ["--#{key}", "none"] if type != "none"
        end
        if adapters.empty? || offline.keys.any? { |key| details[key].to_s.empty? }
          raise ActionFailed, "VirtualBox did not report the export copy's networking and host sharing settings"
        end

        vbox("modifyvm", uuid, *offline.values.flatten)
        verify_export_settings(uuid, offline.transform_values(&:last).merge(adapters.transform_values { "none" }), "isolate")
        verify_no_export_overrides(uuid)
        vbox("startvm", uuid, "--type", "headless")
        scrub_guest_keys(uuid, entries)
        shutdown_export_clone(uuid)
        vbox("modifyvm", uuid, *offline.flat_map { |key, (option, _)| [option, details.fetch(key)] })
        verify_export_settings(uuid, details.slice(*offline.keys).merge(adapters), "restore")
      end

      def verify_no_export_overrides(uuid)
        # VBoxInternal settings apply at VM startup and can override the settings above.
        ["global", uuid].each do |scope|
          extra_data = vbox("getextradata", scope, "enumerate")
          if extra_data.include?("VBoxInternal/")
            raise ActionFailed, "Remove VirtualBox VBoxInternal overrides from #{scope == "global" ? "global settings" : "the export copy"} before packaging the VM"
          end
        end
      end

      def verify_export_boot_settings(details)
        settings = REXML::Document.new(File.binread(details.fetch("CfgFile")))
        machine = settings.elements["/VirtualBox/Machine"]
        raise ActionFailed, "Could not establish VirtualBox export copy settings" unless machine

        refuse_host_bound_appliance_settings(machine)
        if machine.get_elements("Hardware/LPT/Port").any? { |port| port.attributes["enabled"] == "true" } ||
            %w{teleporterenabled autostart-enabled recording_enabled tracing-enabled}.any? { |key| details[key] == "on" }
          raise ActionFailed, "Remove host-connected parallel ports, teleporter, autostart, recording and tracing settings before packaging the VM"
        end
      end

      def verify_export_settings(uuid, expected, action)
        details = vm_info(uuid)
        unless details["VMState"] == "poweroff" && details.slice(*expected.keys) == expected
          raise ActionFailed, "Could not #{action} the VirtualBox export copy hardware while it was powered off"
        end
      end

      def shutdown_export_clone(uuid)
        return if vm_info(uuid)["VMState"] == "poweroff"

        vbox("controlvm", uuid, "acpipowerbutton")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
        until vm_info(uuid)["VMState"] == "poweroff"
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            raise ActionFailed, "The VirtualBox export copy did not shut down cleanly after SSH key removal"
          end

          sleep 1
        end
      end
    end
  end
end

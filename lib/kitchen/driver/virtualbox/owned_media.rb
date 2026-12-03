# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

module Kitchen
  module Driver
    module VirtualboxOwnedMedia
      private

      def record_base_disk_identities(uuid, state)
        state[:virtualbox_media_identities] ||= {} if state[:virtualbox_linked_clone]
        return if state.key?(:virtualbox_media_identities) || state[:virtualbox_restore_pending]

        directory = File.realpath(vm_directory(state))
        paths = storage_slots(vm_info(uuid)).values
        state[:virtualbox_media_identities] = registered_base_disks.filter_map do |id, path|
          next unless paths.include?(path) && inside_directory?(path, directory)

          identity = disk_identity(path)
          [id.to_sym, identity] if identity
        end.to_h
      end

      def attach_blank_disk(uuid, state, size)
        unless state[:virtualbox_media_identities]
          raise ActionFailed, "Recreate the VirtualBox instance before enabling driver.disk_size_mib"
        end

        info = vm_info(uuid)
        id = state[:virtualbox_blank_disk_uuid]
        if state[:virtualbox_disk_size_mib] && state[:virtualbox_disk_size_mib] != size
          raise ActionFailed, "Destroy the VirtualBox instance before changing driver.disk_size_mib"
        end

        if id
          path = verified_owned_disks(state)[id]
          raise ActionFailed, "Cannot verify the VirtualBox blank disk identity" unless path

          return if storage_slots(info).value?(path)
        end

        unless info.fetch("VMState") == "poweroff"
          raise ActionFailed, "Power off the VirtualBox instance before attaching a blank test disk"
        end

        controller, port, device = ensure_free_disk_slot(uuid, info)
        unless id
          path = File.join(File.realpath(vm_directory(state)), "test-disk-#{SecureRandom.uuid}.vdi")
          vbox("createmedium", "disk", "--filename", path, "--size", size.to_s, "--format", "VDI")
          id = registered_base_disks.key(path)
          identity = disk_identity(path)
          raise ActionFailed, "VirtualBox did not report the new blank disk identity" unless id && identity

          state[:virtualbox_media_identities][id.to_sym] = identity
          state[:virtualbox_blank_disk_uuid] = id
          state[:virtualbox_disk_size_mib] = size
          checkpoint(state)
        end
        vbox("storageattach", uuid, "--storagectl", controller, "--port", port, "--device", device,
          "--type", "hdd", "--medium", id)
      end

      def ensure_free_disk_slot(uuid, info)
        slots = storage_slots(info)
        expandable = nil
        info.each_key do |key|
          next unless (match = /\Astoragecontrollername(\d+)\z/.match(key))

          index = match[1]
          type = info["storagecontrollertype#{index}"]
          next if %w{I82078 USB}.include?(type)

          name = info.fetch(key)
          devices = %w{PIIX3 PIIX4 ICH6}.include?(type) ? %w{0 1} : ["0"]
          port_count = Integer(info.fetch("storagecontrollerportcount#{index}"))
          max_ports = Integer(info.fetch("storagecontrollermaxportcount#{index}", port_count))
          expandable ||= [name, port_count] if port_count < max_ports
          port_count.times do |port|
            devices.each do |device|
              medium = slots[[name, port.to_s, device]]
              return [name, port.to_s, device] if medium.nil? || medium == "none"
            end
          end
        end
        if expandable
          name, port = expandable
          vbox("storagectl", uuid, "--name", name, "--portcount", (port + 1).to_s)
          return [name, port.to_s, "0"]
        end

        raise ActionFailed, "VirtualBox VM has no free disk slot for driver.disk_size_mib"
      end

      def storage_slots(info)
        controllers = info.filter_map { |key, value| value if /\Astoragecontrollername\d+\z/.match?(key) }
        info.each_with_object({}) do |(key, value), slots|
          match = /\A"(.+)-(\d+)-(\d+)"\z/.match(key)
          slots[match.captures] = value if match && controllers.include?(match[1])
        end
      end

      def detach_unowned_media(uuid, info, state)
        owned_disks = verified_owned_disks(state).merge(verified_relocated_disks(uuid, info, state))
        detach_matching_media(uuid, info) do |id, path|
          !%w{none emptydrive}.include?(path) && owned_disks[id] != path
        end
      end

      def verified_relocated_disks(uuid, info, state)
        identities = state[:virtualbox_media_identities]
        return {} if identities.nil? || identities.empty?

        directory = vm_directory(state)
        inventory = nil
        # Recheck the attachment on every attempt before allowing unregistervm to delete the disk.
        storage_slots(info).filter_map do |(controller, port, device), path|
          id = storage_disk_id(info, controller, port, device)
          identity = identities[id&.to_sym]
          next unless identity && identity.first != path
          next unless inside_directory?(identity.first, directory) && inside_directory?(path, directory)
          next if File.exist?(identity.first) || File.symlink?(identity.first)

          current = disk_identity(path, single_link: true)
          next unless current && current.drop(1) == identity.drop(1)

          inventory ||= registered_base_disks
          next unless inventory[id] == path && private_base_medium?(id, uuid)

          [id, path]
        end.to_h
      end

      def private_base_medium?(id, uuid)
        report = vbox("showmediuminfo", "disk", id)
        report.match?(/^Type:[ \t]+normal(?: \(base\))?$/) &&
          !report.match?(/^Child UUIDs?:/) &&
          report.match?(/^In use by VMs:[^\r\n]+ \(UUID: #{Regexp.escape(uuid)}\)$/) &&
          report.scan(/\(UUID: ([0-9a-f-]+)\)/i).flatten == [uuid]
      rescue ActionFailed
        false
      end

      def clean_owned_media(state)
        verified_owned_disks(state).each_key do |id|
          vbox("closemedium", "disk", id, "--delete")
        end
      end

      def verified_owned_disks(state)
        identities = state[:virtualbox_media_identities] || {}
        return {} if identities.empty?

        registered_base_disks.select do |id, path|
          identity = identities[id.to_sym]
          identity && identity == disk_identity(path)
        end
      end

      def disk_identity(path, single_link: false)
        return unless File.realpath(path) == path

        stat = File.lstat(path)
        return if single_link && stat.nlink != 1

        [path, stat.dev, stat.ino] if stat.file?
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      end

      def registered_disk_ids
        hard_disks.keys
      end

      def registered_disk_paths
        hard_disks.values.flat_map { |path, _, location| [path, location] }
      end

      def verify_linked_clone_media(directory, state)
        disks = hard_disks
        state.fetch(:virtualbox_linked_media).each do |chain, identity|
          verify_linked_disk(chain, identity, directory, disks)
        end
      end

      # Base disk ownership uses the exact UUID and location from the inventory.
      # Skip incomplete records and differencing disks in this view.
      def registered_base_disks
        hard_disk_records.filter_map do |id, parent, location|
          [id, location] if id && id == id.downcase && parent == "base" && location
        end.to_h
      end

      # A linked clone needs a complete inventory to verify its parent chain.
      def hard_disks
        hard_disk_records.to_h do |id, parent, location|
          raise ActionFailed, "VirtualBox returned an incomplete hard disk record" unless id && parent && location

          [id.downcase, [canonical_path(location), parent.downcase, location]]
        end
      end

      def hard_disk_records
        vbox("list", "hdds").split(/\n\s*\n/).map do |entry|
          id = entry[/^UUID:[ \t]+([0-9a-f-]+)$/i, 1]
          parent = entry[/^Parent UUID:[ \t]+(\S+)$/, 1]
          location = entry[/^Location:[ \t]+(.+)$/, 1]
          [id, parent, location]
        end
      end

      def require_linked_clone_media(state)
        return if state[:virtualbox_linked_media]

        raise ActionFailed, "Cannot verify the disks created by this linked clone. Inspect the VM and its media before retrying."
      end

      def record_linked_clone_media(state, expected_disks)
        return if state[:virtualbox_linked_media]

        existing = state[:virtualbox_existing_disks]
        raise ActionFailed, "VirtualBox linked clone state is missing its original disk inventory" unless existing

        directory = vm_directory(state)
        disks = hard_disks
        info = managed_vm_info(state)
        state[:virtualbox_linked_media] = expected_disks.map do |(controller, port, device), expected_parent|
          id = storage_disk_id(info, controller, port, device)&.downcase
          path, parent = disks[id]
          unless id && !existing.include?(id) && inside_directory?(path, directory) && parent == expected_parent
            raise ActionFailed, "Cannot verify the linked clone disk for #{controller} port #{port}, device #{device}"
          end

          chain = linked_parent_chain(id, disks)
          unless chain.drop(1).all? { |ancestor, _, _| existing.include?(ancestor) }
            raise ActionFailed, "VirtualBox disk #{id} has an unexpected parent chain"
          end

          [chain, file_identity(path)]
        end
        checkpoint(state)
      end

      def linked_parent_chain(id, disks)
        chain = []
        until id == "base"
          path, parent = disks[id]
          if !path || chain.any? { |ancestor, _, _| ancestor == id }
            raise ActionFailed, "VirtualBox could not verify linked disk #{id} and its parent chain"
          end

          chain << [id, path, parent]
          id = parent
        end
        chain
      end

      def detach_linked_clone_owned_disks(uuid, info, state)
        owned_disks = verified_owned_disks(state)
        detach_matching_media(uuid, info) { |id, path| owned_disks.key?(id) && owned_disks[id] == path }
      end

      def detach_matching_media(uuid, info)
        storage_slots(info).each do |(controller, port, device), path|
          id = storage_disk_id(info, controller, port, device)
          next unless yield(id, path)

          vbox("storageattach", uuid, "--storagectl", controller, "--port", port, "--device", device, "--medium", "none")
        end
      end

      def storage_disk_id(info, controller, port, device)
        info[%Q{"#{controller}-ImageUUID-#{port}-#{device}"}]
      end

      def close_linked_clone_media(directory, state)
        state.fetch(:virtualbox_linked_media).each do |chain, identity|
          id, path, = chain.first
          disks = hard_disks
          next if !disks.key?(id) && !File.exist?(path) && !File.symlink?(path)

          verify_linked_disk(chain, identity, directory, disks)
          if disks.key?(id)
            vbox("closemedium", "disk", id, "--delete")
          else
            # Unregistering can also close a medium. Only unlink the same file we recorded.
            File.unlink(path)
          end
        end
      end

      def verify_linked_disk(chain, identity, directory, disks)
        id, path, parent = chain.first
        other_disk_at_path = disks.any? { |other, (location, _)| other != id && location == path }
        current_chain = disks.key?(id) ? linked_parent_chain(id, disks) : [chain.first, *linked_parent_chain(parent, disks)]
        unless inside_directory?(path, directory) && !other_disk_at_path && current_chain == chain &&
            canonical_path(path) == path && file_identity(path) == identity
          raise ActionFailed, "VirtualBox linked disk #{id} or its parent chain changed"
        end
      end
    end
  end
end

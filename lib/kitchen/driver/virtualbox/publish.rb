# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require_relative "publication"

module Kitchen
  module Driver
    module VirtualboxPublish
      def publish(state)
        unless state_file.respond_to?(:with_publication_lock) && state_file.respond_to?(:write_atomically) && defined?(Box::Package)
          raise ActionFailed, "VirtualBox publication requires Test Kitchen 5 with publication locking and verified lifecycle hooks"
        end

        with_instance_lifecycle do
          saved = state_file.read
          verify_publication_state(state, saved)
          directory = vm_directory(saved)
          require_no_export_clone(directory)
          details = managed_vm_info(saved)
          unless details["VMState"] == "poweroff"
            raise ActionFailed, "Seal the verified guest and shut it down completely before VirtualBox publication"
          end

          architecture = package_architecture(details)
          unless architecture && instance.transport[:name].to_s == "ssh" && !export_key_history(saved).empty?
            raise ActionFailed, "Publish a prepared Linux arm64 or amd64 VirtualBox guest with Kitchen-generated SSH access"
          end

          close_stopped_guest_session
          registry = publication_registry(architecture)
          source = publication_source(saved)
          check = lambda do
            unless state_file.read == saved && package_architecture(managed_vm_info(saved)) == architecture &&
                publication_source(saved) == source
              raise ActionFailed, "Verified VirtualBox source changed during publication"
            end
          end
          publication = VirtualboxPublication.new(directory, state_file, saved, registry, source)
          release = publication.publish(progress: method(:info), check: check) do |archive|
            package_stopped_vm(saved, output: archive, expected_architecture: architecture)
          end
          info("Published #{config[:publish_box]} #{config[:publish_version]} (virtualbox/#{architecture}) to #{release}")
          release
        end
      end

      private

      # Build reuses the verification transport. The seal hook has already
      # stopped the SSH server, so drain its disconnect before the upload.
      def close_stopped_guest_session
        require "net/ssh" unless defined?(Net::SSH::Disconnect)
        instance.transport.cleanup!
      rescue Net::SSH::Disconnect, EOFError, Errno::ECONNRESET, Errno::EPIPE
        debug("The powered-off VirtualBox guest already closed its SSH session")
      end

      def verify_publication_state(state, saved)
        unless state == saved && saved[:last_action] == "verify" && saved[:last_error].nil? &&
            !saved[:verification_in_progress] && !saved[:publication_cleanup_pending] && !saved[:virtualbox_restore_pending] &&
            %i{last_action_id instance_session_id virtualbox_token virtualbox_uuid}.all? { |key| Virtualbox::UUID_PATTERN.match?(saved[key].to_s) }
          raise ActionFailed, "Run kitchen verify successfully before publishing this VirtualBox instance"
        end
      end

      def publication_source(state)
        keys = export_key_history(state)
        media = verify_package_source(state.fetch(:virtualbox_uuid), state, keys)
        state.slice(:virtualbox_token, :virtualbox_uuid, :instance_session_id, :last_action_id)
          .merge(source_sha256: Digest::SHA256.hexdigest(JSON.generate([media, keys])))
      end

      def publication_registry(architecture)
        require "kitchen/box/cinc_boxes"
        Box::CincBoxes.new(url: config[:publish_url], box: config[:publish_box], version: config[:publish_version],
          token: ENV["KITCHEN_CINC_BOXES_TOKEN"], provider: "virtualbox", architecture: architecture)
      rescue LoadError => e
        raise unless e.path == "kitchen/box/cinc_boxes"

        raise ActionFailed, "VirtualBox publication requires Test Kitchen 5 with Cinc Boxes support"
      end
    end
  end
end

# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require_relative "publication_archive"

module Kitchen
  module Driver
    # Keep the exact verified export across a failed upload or lost release response.
    class VirtualboxPublication
      def initialize(directory, file, state, registry, source)
        @file = file
        @state = state
        @registry = registry
        @key = registry.release_key.to_sym
        @archive = VirtualboxPublicationArchive.new(directory, @key)
        @identity = source.merge(destination: registry.coordinates)
      end

      def publish(progress:, check:)
        pending = @state.dig(:virtualbox_publications, @key)
        if pending
          unless pending.slice(*@identity.keys) == @identity
            raise ActionFailed, "A different VirtualBox source or verification owns this release. Choose a new publish_version."
          end

          # A crash between unlink and the last checkpoint must not trigger a
          # second export, even if the registry no longer has the release.
          if pending[:released] && !@archive.exist?
            release = @registry.verify_release(pending.fetch(:sha256), pending.fetch(:bytes))
            save(nil)
            return release
          end
          @archive.verify(pending)
        elsif @archive.exist?
          raise ActionFailed, "Unrecorded VirtualBox publication archive: #{@archive.path}"
        end

        status = @registry.prepare(resume: !!pending)
        check.call
        unless pending
          yield @archive.path
          pending = @identity.merge(@archive.fingerprint)
          check.call
          save(pending)
        end

        @archive.verify(pending)
        release = @registry.publish(@archive.path, active: status == "active", checksum: pending.fetch(:sha256), &progress)
        save(pending.merge(released: true))
        @archive.verify(pending)
        File.unlink(@archive.path)
        save(nil)
        release
      rescue SystemCallError, IOError => e
        raise ActionFailed, "Cannot access VirtualBox publication archive: #{e.message}"
      end

      private

      def save(record)
        raise ActionFailed, "VirtualBox publication state changed" unless @file.read == @state

        records = @state.fetch(:virtualbox_publications, {}).dup
        record ? records[@key] = record : records.delete(@key)
        @state = @state.merge(virtualbox_publications: records)
        @state.delete(:virtualbox_publications) if records.empty?
        @file.write_atomically(@state)
      end
    end
  end
end

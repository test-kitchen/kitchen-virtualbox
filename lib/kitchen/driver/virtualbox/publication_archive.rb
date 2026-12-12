# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

module Kitchen
  module Driver
    class VirtualboxPublicationArchive
      attr_reader :path

      def initialize(directory, key)
        unless /\A[0-9a-f]{64}\z/.match?(key.to_s)
          raise ActionFailed, "Invalid VirtualBox publication key"
        end

        @directory = directory
        @path = File.join(directory, "publish-#{key}.box")
      end

      def exist?
        check_directory
        File.exist?(path) || File.symlink?(path)
      end

      def fingerprint
        check_directory
        stat = File.lstat(path)
        unless stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o777) == 0o600 && stat.size > 0
          raise ActionFailed, "Invalid private VirtualBox publication archive: #{path}"
        end

        { device: stat.dev, inode: stat.ino, bytes: stat.size, sha256: Digest::SHA256.file(path).hexdigest }
      end

      def verify(record)
        current = fingerprint
        unless record.slice(*current.keys) == current
          raise ActionFailed, "Retained VirtualBox publication archive changed: #{path}"
        end
      end

      # Destroy and replacement lose the old instance's publication checkpoints.
      # Verify every retained file before deleting any of them.
      def self.discard(directory, state)
        records = state.fetch(:virtualbox_publications, {})
        names = File.directory?(directory) ? Dir.children(directory).grep(/\Apublish-.*\.box\z/) : []
        files = names.map do |name|
          key = name.delete_prefix("publish-").delete_suffix(".box")
          record = records[key.to_sym]
          destination = record && record[:destination]
          unless destination.is_a?(Array) && destination.size == 5 && destination[3] == "virtualbox" &&
              Digest::SHA256.hexdigest(destination.take(3).join("\0")) == key &&
              %i{virtualbox_token virtualbox_uuid instance_session_id}.all? { |field| state[field] && state[field] == record[field] }
            raise ActionFailed, "Unrecognised VirtualBox publication archive: #{File.join(directory, name)}"
          end

          archive = new(directory, key)
          archive.verify(record)
          archive.path
        end
        files.each { |path| File.unlink(path) }
        state.delete(:virtualbox_publications)
      rescue ActionFailed, SystemCallError, IOError => e
        raise ActionFailed, "Inspect the retained VirtualBox publication files before retrying cleanup. #{e.message}"
      end

      private

      def check_directory
        stat = File.lstat(@directory)
        unless stat.directory? && stat.owned? && (stat.mode & 0o077) == 0 && File.realpath(@directory) == @directory
          raise ActionFailed, "VirtualBox publication requires a private instance directory"
        end
      end
    end
  end
end

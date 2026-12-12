# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "json" unless defined?(JSON)

module Kitchen
  module Driver
    module VirtualboxSshKeys
      USERNAME = /\A[\w.%-]+\$?\z/
      PUBLIC_KEY = %r{\Assh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}\z}
      KEY_HISTORY_ERROR = ("Cannot safely remove the Kitchen-injected SSH key without verified key history. " \
        "Recreate the instance before retrying the export.").freeze
      BOOTSTRAP_ERROR = "Could not bootstrap SSH through VirtualBox Guest Additions".freeze
      SCRUB_ERROR = "Could not verify the Kitchen-generated SSH key on the export copy through VirtualBox Guest Additions".freeze

      CHECK_HOME = <<~'SH'.freeze
        set -eu
        [ "$(id -un)" = "$1" ]
        home=$(CDPATH= cd -P -- "$HOME" && pwd -P)
        case "$home" in /*) ;; *) exit 1;; esac
        [ -r "$home" ] && [ -x "$home" ] || exit 1
      SH

      CHECK_KEY_PATH = <<~'SH'.freeze
        [ "$home" = "$2" ]
        dir="$home/.ssh"
        keys="$dir/authorized_keys"
        [ ! -L "$dir" ] && [ ! -L "$keys" ] || exit 1
        if [ -e "$dir" ]; then
          [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || exit 1
        fi
        if [ -e "$keys" ]; then
          [ -f "$keys" ] && [ -r "$keys" ] || exit 1
        fi
      SH

      KEY_FILTER = <<~'AWK'.freeze
        function matches_blob(candidate) {
          # OpenSSH's Base64 decoder ignores whitespace inside the blob token.
          gsub(/[[:space:]]/, "", candidate)
          return candidate == blob
        }
        # OpenSSH accepts an optional options field with quoted whitespace.
        function matches(line,   i, c, quoted, rest, fields) {
          sub(/^[ \t]+/, "", line)
          if (line ~ /^[#]/) return 0
          split(line, fields, /[ \t]+/)
          if (fields[1] == type) return matches_blob(fields[2])
          for (i = 1; i <= length(line); i++) {
            c = substr(line, i, 1)
            if (c == "\\" && substr(line, i+1, 1) == "\"") i++
            else if (c == "\"") quoted = !quoted
            else if (!quoted && c ~ /[ \t]/) break
          }
          rest = substr(line, i)
          sub(/^[ \t]+/, "", rest)
          split(rest, fields, /[ \t]+/)
          return !quoted && fields[1] == type && matches_blob(fields[2])
        }
        {
          if (keep) printf "%s\n", previous
          keep = !matches($0)
          previous = $0
          if (!keep) found = 1
        }
        END {
          if (verify) exit(found ? 1 : 0)
          if (keep) printf "%s%s", previous, (last_byte == 10 ? "\n" : "")
        }
      AWK

      SCRUB_KEY = CHECK_HOME + CHECK_KEY_PATH + <<~'SH'.freeze
        export LC_ALL=C
        if [ -e "$keys" ]; then
          # Refuse binary input, on which POSIX text utilities may drop bytes.
          tr -d '\000' < "$keys" | cmp -s "$keys" -
          tail_byte=$(tail -c 1 "$keys")
          if [ -z "$tail_byte" ]; then tail_byte=10; else tail_byte=0; fi
          temp=$(mktemp "$dir/kitchen-export-keys.XXXXXXXX")
          trap 'rm -f -- "$temp"' EXIT
          awk -v type="$3" -v blob="$4" -v last_byte="$tail_byte" "$5" "$keys" > "$temp"
          if ! cmp -s "$keys" "$temp"; then
            [ "$(find "$keys" -links 1 -print)" = "$keys" ]
            # This disk is disposable. Keep the existing file's owner, mode and ACLs.
            touch -r "$keys" "$temp"
            cat "$temp" > "$keys"
            cmp -s "$temp" "$keys"
            touch -r "$temp" "$keys"
          fi
          awk -v type="$3" -v blob="$4" -v verify=1 "$5" "$keys" > /dev/null
        fi
        printf '%s\n' kitchen-key-verified
      SH

      CHECK_HOST_KEYS = <<~'SH'.freeze
        set -eu
        [ -r /etc/ssh ] && [ -x /etc/ssh ] || exit 1
        for key in /etc/ssh/ssh_host_*_key; do
          [ ! -e "$key" ] && [ ! -L "$key" ] || exit 1
        done
        printf '%s\n' kitchen-host-keys-absent
      SH
      HOST_KEY_ERROR = "Cannot verify that SSH host keys are absent. Prepare the guest to generate them only on networked boot.".freeze

      private_constant :CHECK_HOST_KEYS, :HOST_KEY_ERROR
      private_constant :USERNAME, :PUBLIC_KEY, :KEY_HISTORY_ERROR, :BOOTSTRAP_ERROR, :SCRUB_ERROR,
        :CHECK_HOME, :CHECK_KEY_PATH, :KEY_FILTER, :SCRUB_KEY

      private

      def key_history_path(state)
        File.join(vm_directory(state), "no-kitchen-key")
      end

      def invalidate_key_history(state)
        File.delete(key_history_path(state))
      rescue Errno::ENOENT
        nil
      end

      def record_clean_key_history(state, uuid)
        File.write(key_history_path(state), uuid, mode: "wx", perm: 0o600)
      end

      def recorded_key_history(state, uuid = state[:virtualbox_uuid])
        path = key_history_path(state)
        return unless File.file?(path) && !File.symlink?(path)

        content = File.read(path, mode: File::RDONLY | File::NOFOLLOW)
        if content == uuid && !state[:virtualbox_key_injected] && !state[:virtualbox_generated_key]
          return []
        end

        record = JSON.parse(content)
        return unless record.is_a?(Hash) && record.values_at("version", "uuid") == [1, uuid]

        keys = record["keys"]
        keys if keys.is_a?(Array) && !keys.empty? && keys.all? { |entry| valid_key_history_entry?(entry) }
      rescue JSON::ParserError, Errno::ENOENT, Errno::ELOOP
        nil
      end

      def valid_key_history_entry?(entry)
        entry.is_a?(Array) && entry.length == 3 && entry.all?(String) &&
          USERNAME.match?(entry[0]) && entry[1].start_with?("/") && !entry[1].match?(/[\x00\r\n]/) &&
          PUBLIC_KEY.match?(entry[2])
      end

      def export_key_history(state)
        entries = recorded_key_history(state)
        if !entries || (entries.empty? && local_key_exists?(state))
          raise ActionFailed, KEY_HISTORY_ERROR
        end

        entries
      end

      def local_key_exists?(state)
        key = File.join(vm_directory(state), "ssh_key")
        File.exist?(key) || File.symlink?(key)
      end

      def install_guest_key(uuid, user, arguments, state, history)
        unless history
          invalidate_key_history(state)
          return write_guest_key(uuid, user, arguments, state)
        end

        home_script = CHECK_HOME + "printf '%s\\n' \"$home\"\n"
        home = run_guest_shell(uuid, user, ["-c", home_script, "kitchen-key-home", user], BOOTSTRAP_ERROR).chomp
        entry = [user, home, arguments.fetch(6).split.take(2).join(" ")]
        unless valid_key_history_entry?(entry)
          raise ActionFailed, "Could not establish the VirtualBox account, guest home and public key for SSH bootstrap"
        end

        # Guest control may have changed authorized_keys before returning an error.
        # Persist each possible write, including changes to the key or the account.
        path = key_history_path(state)
        Tempfile.create(".ssh-key-history-", File.dirname(path)) do |file|
          file.write(JSON.generate(version: 1, uuid: uuid, keys: (history | [entry])))
          file.fsync
          File.rename(file.path, path)
        end
        File.open(File.dirname(path), &:fsync)

        guarded = CHECK_HOME + CHECK_KEY_PATH + "export HOME=\"$home\"\nshift 2\n" + arguments.fetch(1)
        write_guest_key(uuid, user, ["-c", guarded, arguments.fetch(2), user, home, *arguments.drop(3)], state)
      end

      def write_guest_key(uuid, user, arguments, state)
        # The read-only home probe can be retried without invalidating a clean import.
        state[:virtualbox_key_injected] = true
        checkpoint(state)
        run_guest_shell(uuid, user, arguments, BOOTSTRAP_ERROR)
      end

      def scrub_guest_keys(uuid, entries)
        entries.each do |user, home, key|
          type, blob = key.split
          # Only retry the read-only Guest Additions readiness probe. A failed write
          # may have left a partial file that would pass an absence-only check.
          run_guest_shell(uuid, user, ["-c", CHECK_HOME, "kitchen-key-ready", user, home], SCRUB_ERROR)
          args = ["-c", SCRUB_KEY, "kitchen-key-export", user, home, type, blob, KEY_FILTER]
          result = run_guest_shell(uuid, user, args, SCRUB_ERROR, retry_on_failure: false)
          raise ActionFailed, SCRUB_ERROR unless result.chomp == "kitchen-key-verified"
        end

        result = run_guest_shell(uuid, entries.first.first, ["-c", CHECK_HOST_KEYS], HOST_KEY_ERROR, retry_on_failure: false)
        raise ActionFailed, HOST_KEY_ERROR unless result.chomp == "kitchen-host-keys-absent"
      end
    end
  end
end

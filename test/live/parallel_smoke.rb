# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "digest"
require "fileutils"
require "open3"
require "socket"
require "tmpdir"
require "yaml"

box = File.realpath(ENV.fetch("KITCHEN_VIRTUALBOX_UBUNTU_BOX"))
digest = Digest::SHA256.file(box).hexdigest
vbox = ENV.fetch("VBOXMANAGE", "VBoxManage")
kitchen = ENV.fetch("KITCHEN", "kitchen")

def run!(*command, success: true)
  output, status = Open3.capture2e(*command)
  puts "$ #{command.join(" ")}\n#{output}"
  raise "Unexpected exit status #{status.exitstatus}" unless status.success? == success

  output
end

dir = Dir.mktmpdir("kitchen-vbox-parallel-")
cleaned = false
begin
  Dir.chdir(dir) do
    listener = TCPServer.new("127.0.0.1", 0)
    port = listener.addr[1]
    File.write("kitchen.yml", <<~YAML)
      driver:
        name: virtualbox
        box: #{box.inspect}
        vboxmanage: #{vbox.inspect}
      transport:
        username: vagrant
        max_wait_until_ready: 120
      provisioner:
        name: shell
      platforms:
        - name: linux
      suites:
        - name: alpha
        - name: beta
        - name: collision
          driver:
            port_forward: { host_port: #{port}, guest_port: 8080 }
    YAML
    names = %w{alpha-linux beta-linux collision-linux}
    begin
      run!(vbox, "--version")
      # Separate Kitchen processes ensure both create actions overlap.
      threads = names.first(2).map { |name| Thread.new { run!(kitchen, "create", name) } }
      failures = threads.filter_map do |thread|
        thread.value
        nil
      rescue StandardError => e
        e
      end
      raise failures.first unless failures.empty?

      states = names.first(2).map { |name| YAML.safe_load_file(".kitchen/#{name}.yml") }
      ids = states.map { |state| state.fetch("virtualbox_uuid") }
      ports = states.map { |state| state.fetch("port") }
      raise "VM UUIDs or endpoints are not independent" unless ids.uniq.size == 2 && ports.uniq.size == 2 && states.all? { |s| s.fetch("hostname") == "127.0.0.1" }

      guests = names.first(2).map do |name|
        output = run!(kitchen, "exec", name, "-c", "printf 'SMOKE_ID='; cat /etc/machine-id; printf 'SMOKE_MAC='; cat /sys/class/net/*/address; cat /etc/os-release; uname -a")
        output.scan(/SMOKE_(?:ID|MAC)=([0-9a-f:]+)/).flatten
      end
      raise "Guest identities are not independent: #{guests.inspect}" unless guests.all? { |g| g.size == 2 } && guests.transpose.all? { |values| values.uniq.size == 2 }

      ids.each_with_index do |id, index|
        info = run!(vbox, "showvminfo", id, "--machinereadable")
        mac = info[/^macaddress1="([0-9A-F]+)"$/, 1]
        raise "Guest MAC does not match VirtualBox" unless mac && mac.downcase == guests[index][1].delete(":")
      end
      run!(kitchen, "create", names.last, success: false)
      log = File.read(".kitchen/logs/#{names.last}.log")
      raise "No collision error: #{log}" unless log.include?("Could not bind VirtualBox port forward")

      listener.close
      run!(kitchen, "create", names.last)
      names.first(2).each_with_index do |name, index|
        output = run!(kitchen, "exec", name, "-c", "cat /etc/machine-id")
        raise "Guest changed after retry" unless output.include?(guests[index][0])

        state = YAML.safe_load_file(".kitchen/#{name}.yml")
        raise "Endpoint changed after retry" unless state.fetch("port") == ports[index]
      end
      puts "VM UUIDs: #{ids.join(", ")}; loopback ports: #{ports.join(", ")}; guest identities: #{guests.inspect}"
    ensure
      listener.close unless listener.closed?
      inventory_errors = []
      recorded_states = names.filter_map do |name|
        path = ".kitchen/#{name}.yml"
        next unless File.file?(path)

        saved_state = YAML.safe_load_file(path)
        saved_state.fetch("virtualbox_uuid")
        saved_state
      rescue StandardError => e
        warn "Could not read saved state for #{name}: #{e.message}"
        inventory_errors << e
        nil
      end
      failures = names.filter_map do |name|
        run!(kitchen, "destroy", name)
        nil
      rescue StandardError => e
        warn "Cleanup failed for #{name}: #{e.message}"
        e
      end
      raise "Cleanup failed for #{failures.size} instance(s)" unless failures.empty?

      registered = run!(vbox, "list", "vms")
      registered_media = run!(vbox, "list", "hdds")
      recorded_states.each do |state|
        raise "A smoke VM remains registered" if registered.include?(state.fetch("virtualbox_uuid"))

        directory = ".kitchen/virtualbox-#{state.fetch("virtualbox_token")}"
        raise "A smoke VM directory remains: #{directory}" if File.exist?(directory)

        state.fetch("virtualbox_media_identities", {}).each do |id, (path, _)|
          if registered_media.include?(id) || File.exist?(path) || File.symlink?(path)
            raise "A smoke VM disk remains: #{path}"
          end
        end
      end
      raise "Could not verify all saved VM identities" unless inventory_errors.empty?
      raise "Shared box changed" unless Digest::SHA256.file(box).hexdigest == digest

      cleaned = true
    end
  end
ensure
  if cleaned
    FileUtils.remove_entry(dir)
  else
    warn "Smoke project retained for recovery: #{dir}"
  end
end

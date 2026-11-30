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

def inspect_guest!(kitchen, name, uuid, vbox, address:, network:)
  output = run!(kitchen, "exec", name, "-c", <<~SH)
    printf 'SMOKE_ID='
    cat /etc/machine-id
    for mac in /sys/class/net/*/address; do
      case "$mac" in */lo/address) continue ;; esac
      printf 'SMOKE_MAC='
      cat "$mac"
    done
    ip -o -4 addr show | awk '{print "SMOKE_ADDRESS=" $4}'
  SH
  machine_id = output[/SMOKE_ID=([0-9a-f]{32})/, 1]
  macs = output.scan(/SMOKE_MAC=([0-9a-f:]+)/).flatten.map { |mac| mac.delete(":") }
  addresses = output.scan(%r{SMOKE_ADDRESS=([0-9./]+)}).flatten
  raise "Missing guest machine ID for #{name}" unless machine_id
  raise "Missing private address for #{name}: #{addresses.inspect}" unless addresses.include?("#{address}/24")

  info = run!(vbox, "showvminfo", uuid, "--machinereadable")
  unless info.lines(chomp: true).include?('nic2="intnet"') && info.lines(chomp: true).include?("intnet2=\"#{network}\"")
    raise "VirtualBox private adapter for #{name} is not attached to #{network}"
  end

  expected_macs = info.scan(/^macaddress[12]="([0-9A-F]{12})"$/).flatten.map(&:downcase)
  unless expected_macs.size == 2 && expected_macs.uniq.size == 2 && macs.sort == expected_macs.sort
    raise "Guest and VirtualBox adapter MACs differ for #{name}: #{macs.inspect}, #{expected_macs.inspect}"
  end

  [machine_id, macs]
end

def verify_private_ping!(kitchen, name, source, target, expected_exit:)
  output = run!(kitchen, "exec", name, "-c",
    "ping -I #{source} -c 2 -W 1 #{target}; printf 'SMOKE_PING_EXIT=%s\\n' \"$?\"")
  actual_exit = output[/SMOKE_PING_EXIT=(\d+)/, 1]
  raise "Private ping from #{name} (#{source}) to #{target} returned #{actual_exit.inspect}, expected #{expected_exit}" unless actual_exit == expected_exit.to_s
end

dir = Dir.mktmpdir("kitchen-vbox-parallel-")
cleaned = false
begin
  Dir.chdir(dir) do
    listener = TCPServer.new("127.0.0.1", 0)
    port = listener.addr[1]
    network = File.basename(dir)
    alpha_address, beta_address, collision_address = %w{192.0.2.31 192.0.2.32 192.0.2.33}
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
          driver:
            private_network: #{network}
            private_address: #{alpha_address}/24
        - name: beta
          driver:
            private_network: #{network}
            private_address: #{beta_address}/24
        - name: collision
          driver:
            private_network: #{network}-isolated
            private_address: #{collision_address}/24
            port_forward: { host_port: #{port}, guest_port: 8080 }
    YAML
    names = %w{alpha-linux beta-linux collision-linux}
    begin
      run!(vbox, "--version")
      # Connect to the host service before exercising concurrent VM operations.
      run!(vbox, "list", "vms")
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

      guests = names.first(2).zip(ids, [alpha_address, beta_address]).map do |name, id, address|
        inspect_guest!(kitchen, name, id, vbox, address: address, network: network)
      end
      run!(kitchen, "create", names.last, success: false)
      log = File.read(".kitchen/logs/#{names.last}.log")
      raise "No collision error: #{log}" unless log.include?("Could not bind VirtualBox port forward")

      listener.close
      run!(kitchen, "create", names.last)
      isolated = YAML.safe_load_file(".kitchen/#{names.last}.yml")
      if isolated.fetch("hostname") != "127.0.0.1" || ports.include?(isolated.fetch("port")) || ids.include?(isolated.fetch("virtualbox_uuid"))
        raise "Isolated VM reused a management endpoint or UUID"
      end

      guests << inspect_guest!(kitchen, names.last, isolated.fetch("virtualbox_uuid"), vbox,
        address: collision_address, network: "#{network}-isolated")
      machine_ids, guest_macs = guests.transpose
      unless machine_ids.uniq.size == 3 && guest_macs.flatten.uniq.size == 6
        raise "Guest identities are not independent: #{guests.inspect}"
      end

      verify_private_ping!(kitchen, names[0], alpha_address, beta_address, expected_exit: 0)
      verify_private_ping!(kitchen, names[1], beta_address, alpha_address, expected_exit: 0)
      names.first(2).zip([alpha_address, beta_address]).each do |name, address|
        verify_private_ping!(kitchen, name, address, collision_address, expected_exit: 1)
        verify_private_ping!(kitchen, names.last, collision_address, address, expected_exit: 1)
      end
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

      names.each do |name|
        state_path = ".kitchen/#{name}.yml"
        raise "Kitchen state remains: #{state_path}" if File.exist?(state_path) || File.symlink?(state_path)
      end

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

# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
token = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
snapshot = "cccccccc-cccc-cccc-cccc-cccccccccccc"
online_snapshot = "dddddddd-dddd-dddd-dddd-dddddddddddd"
retired_share_snapshot = "11111111-1111-1111-1111-111111111111"
changed_share_snapshot = "22222222-2222-2222-2222-222222222222"
name = "kitchen-default-linux-#{token}"
lib = File.expand_path("../lib", __dir__)
cli = File.expand_path("../exe/kitchen-virtualbox-restore", __dir__)

Dir.mktmpdir("kitchen-virtualbox-restore-") do |root|
  FileUtils.mkdir_p(File.join(root, "state"))
  File.symlink("state", File.join(root, ".kitchen"))
  vm_dir = File.join(root, ".kitchen", "virtualbox-#{token}", name)
  FileUtils.mkdir_p(vm_dir)
  vm_config = File.join(vm_dir, "#{name}.vbox")
  File.write(vm_config, <<~XML)
    <VirtualBox xmlns="http://www.virtualbox.org/">
      <Machine>
        <Hardware><SharedFolders>
          <SharedFolder name="kitchen-0123456789abcdef" hostPath="/inherited" writable="false"/>
        </SharedFolders></Hardware>
        <Snapshot uuid="{#{snapshot}}">
          <Hardware><SharedFolders>
            <SharedFolder name="kitchen-0123456789abcdef" hostPath="/inherited" writable="false"/>
            <SharedFolder name="user-share" hostPath="/user"/>
          </SharedFolders></Hardware>
          <Snapshots>
            <Snapshot uuid="{#{online_snapshot}}" stateFile="Snapshots/online.sav"/>
            <Snapshot uuid="{#{retired_share_snapshot}}">
              <Hardware><SharedFolders>
                <SharedFolder name="kitchen-fedcba9876543210" hostPath="/retired" writable="true"/>
              </SharedFolders></Hardware>
            </Snapshot>
            <Snapshot uuid="{#{changed_share_snapshot}}">
              <Hardware><SharedFolders>
                <SharedFolder name="kitchen-0123456789abcdef" hostPath="/inherited" writable="true"/>
              </SharedFolders></Hardware>
            </Snapshot>
          </Snapshots>
        </Snapshot>
      </Machine>
    </VirtualBox>
  XML
  backend = File.join(root, "vbox")
  File.write(backend, <<~RUBY)
    #!#{RbConfig.ruby}
    require "yaml"

    vm = YAML.safe_load_file("vm.yml") if File.exist?("vm.yml")
    case ARGV
    when ["showvminfo", "#{uuid}", "--machinereadable"]
      puts %Q(name="#{name}")
      puts %Q(UUID="#{uuid}")
      puts %Q(CfgFile="\#{ENV.fetch("VM_CONFIG")}")
      puts %Q(VMState="\#{vm ? vm.fetch("state") : ENV.fetch("VM_STATE", "poweroff")}")
      puts 'nic1="nat"'
      puts %Q(Forwarding(0)="\#{vm.fetch("rule")}") if vm && vm["rule"]
    when ["modifyvm", "#{uuid}", "--nat-pf1", "delete", "snapshot-ssh"]
      unless vm.values_at("state", "rule") == ["poweroff", "snapshot-ssh,tcp,127.0.0.1,2222,,22"]
        abort "Expected the snapshot's existing forwarding rule on a powered-off VM"
      end

      vm.delete("rule")
      File.write("vm.yml", YAML.dump(vm))
    when ["startvm", "#{uuid}", "--type", "headless"]
      abort "Expected powered-off VM" unless vm.fetch("state") == "poweroff"

      vm["state"] = "running"
      File.write("vm.yml", YAML.dump(vm))
    when ["snapshot", "#{uuid}", "restore", "#{snapshot}"]
      abort "interrupted restore" if ENV["INTERRUPT_RESTORE"]
      File.write("restored", "#{snapshot}")
      File.write("vm.yml", YAML.dump("state" => "poweroff", "rule" => "snapshot-ssh,tcp,127.0.0.1,2222,,22"))
    else
      expected = ["modifyvm", "#{uuid}", "--nic1", "nat", "--nat-pf1"]
      rule_pattern = /\\Akitchen-ssh,tcp,127[.]0[.]0[.]1,\\d+,,22\\z/
      unless vm && vm.fetch("state") == "poweroff" && ARGV.take(5) == expected &&
          ARGV.size == 6 && rule_pattern.match?(ARGV.last)
        abort "Unexpected VBoxManage call: \#{ARGV.inspect}"
      end

      vm["rule"] = ARGV.last
      File.write("vm.yml", YAML.dump(vm))
    end
  RUBY
  File.chmod(0o700, backend)
  File.write(File.join(root, "kitchen.yml"), YAML.dump(
    "driver" => { "name" => "virtualbox", "vboxmanage" => backend, "insert_key" => false },
    "transport" => { "name" => "dummy" },
    "provisioner" => { "name" => "dummy" },
    "platforms" => [{ "name" => "linux" }],
    "suites" => [{ "name" => "default" }]
  ))
  state_file = File.join(root, ".kitchen", "default-linux.yml")
  state = YAML.dump("virtualbox_uuid" => uuid, "virtualbox_token" => token, "virtualbox_name" => name,
    "hostname" => "127.0.0.1", "port" => 2222, "last_action" => "converge")
  File.write(state_file, state)

  verify = lambda do |requested, error, changed: false, **environment|
    output, status = Open3.capture2e({ "VM_CONFIG" => vm_config }.merge(environment),
      RbConfig.ruby, "-I", lib, cli, "default-linux", requested, chdir: root)
    restored = File.exist?(File.join(root, "restored"))
    unless error ? !status.success? && !restored && output.include?(error) : status.success? && restored
      abort "Unexpected restore result: #{output}"
    end
    if changed
      expected = YAML.safe_load(state).reject { |key, _| %w{hostname port last_action}.include?(key) }
      expected["virtualbox_restore_pending"] = true
      abort "Kitchen did not invalidate the stale endpoint" unless YAML.load_file(state_file) == expected
    else
      abort "Kitchen state changed" unless File.read(state_file) == state
    end
  end

  verify.call("eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee", "Snapshot does not exist")
  verify.call(online_snapshot, "while the guest is powered off")
  verify.call(retired_share_snapshot, "ambiguous VirtualBox shared folder: kitchen-fedcba9876543210")
  verify.call(changed_share_snapshot, "ambiguous VirtualBox shared folder: kitchen-0123456789abcdef")
  verify.call(snapshot, "powered off", "VM_STATE" => "running")
  verify.call(snapshot, "Kitchen-managed VirtualBox VM", "VM_CONFIG" => state_file)
  File.symlink(state_file, File.join(vm_dir, "foreign.vbox"))
  verify.call(snapshot, "Kitchen-managed VirtualBox VM", "VM_CONFIG" => File.join(vm_dir, "foreign.vbox"))
  File.rename(File.join(root, "kitchen.yml"), File.join(root, "snapshot.yml"))
  verify.call(snapshot, "interrupted restore", changed: true, "KITCHEN_YAML" => "snapshot.yml", "INTERRUPT_RESTORE" => "1")
  output, status = Open3.capture2e({ "KITCHEN_YAML" => "snapshot.yml" },
    RbConfig.ruby, "-I", lib, Gem.bin_path("test-kitchen", "kitchen"), "exec", "default-linux", "-c", "true", chdir: root)
  abort "Kitchen exec did not reject the stale endpoint: #{output}" if status.success? || !output.include?("Run kitchen create")
  verify.call(snapshot, nil, changed: true, "KITCHEN_YAML" => "snapshot.yml")

  readiness = File.join(root, "readiness.rb")
  File.write(readiness, <<~'RUBY')
    require "kitchen/transport/dummy"
    require "yaml"

    module RecordReadinessEndpoint
      def wait_until_ready
        endpoint = options.values_at(:hostname, :port)
        actual_rule = YAML.safe_load_file("vm.yml").fetch("rule")
        unless actual_rule == "kitchen-ssh,tcp,#{endpoint.join(",")},,22"
          raise Kitchen::ActionFailed, "Transport endpoint did not match the live forwarding rule"
        end

        File.write("endpoint.yml", YAML.dump(endpoint))
        raise Kitchen::ActionFailed, "simulated readiness failure" if ENV["FAIL_READINESS"]
      end
    end

    Kitchen::Transport::Dummy::Connection.prepend(RecordReadinessEndpoint)
  RUBY

  vm_file = File.join(root, "vm.yml")
  create = [RbConfig.ruby, "-I", lib, "-r", readiness, Gem.bin_path("test-kitchen", "kitchen"), "create", "default-linux"]
  environment = { "KITCHEN_YAML" => "snapshot.yml", "VM_CONFIG" => vm_config }
  output, status = Open3.capture2e(environment.merge("FAIL_READINESS" => "1"), *create, chdir: root)
  output += File.read(File.join(root, ".kitchen", "logs", "default-linux.log")) unless status.success?
  abort "Expected first create to fail in transport readiness: #{output}" if status.success? || !output.include?("simulated readiness failure")

  endpoint_file = File.join(root, "endpoint.yml")
  endpoint = YAML.safe_load_file(endpoint_file)
  pending = YAML.safe_load_file(state_file)
  abort "The failed create did not leave the restored VM running" unless YAML.safe_load_file(vm_file).fetch("state") == "running"
  abort "The verified loopback endpoint did not survive the failure" unless endpoint.first == "127.0.0.1" &&
    pending.values_at("hostname", "port") == endpoint && pending["virtualbox_restore_pending"]

  File.delete(endpoint_file)
  output, status = Open3.capture2e(environment, *create, chdir: root)
  abort "Retry failed to reconnect to the running restored VM: #{output}" unless status.success?

  recovered = YAML.safe_load_file(state_file)
  abort "Retry did not retain the restored VM and its verified endpoint" unless recovered["virtualbox_uuid"] == uuid &&
    recovered.values_at("hostname", "port") == endpoint && YAML.safe_load_file(endpoint_file) == endpoint &&
    !recovered.key?("virtualbox_restore_pending")
end

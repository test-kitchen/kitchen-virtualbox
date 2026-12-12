# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "json"
require "securerandom"

def argument(key)
  ARGV.fetch(ARGV.index(key) + 1)
end

vm = File.file?("vm.json") ? JSON.parse(File.read("vm.json")) : nil
media = File.file?("media.json") ? JSON.parse(File.read("media.json")) : {}
copy = JSON.parse(File.read("copy.json")) if File.exist?("copy.json")
if ARGV.first == "clonevm"
  directory = argument("--basefolder")
  config = File.join(directory, "copy.vbox")
  disk = File.join(directory, "copy.vdi")
  File.write(config, "<VirtualBox><Machine><Hardware/></Machine></VirtualBox>")
  File.write(disk, "cloned media")
  File.write("copy.json", JSON.generate(name: argument("--name"), uuid: argument("--uuid"),
    config: config, id: SecureRandom.uuid, disk: disk))
  exit
end
if copy && ARGV[1] == copy["uuid"]
  abort "simulated copy unregister failure" if ARGV.first == "unregistervm"
  abort "unexpected copy command" unless ARGV.first == "showvminfo"

  # Omit adapter details so packaging must clean up without booting the copy.
  puts %{name="#{copy["name"]}"}, %{UUID="#{copy["uuid"]}"}, %{CfgFile="#{copy["config"]}"}, 'VMState="poweroff"'
  puts 'storagecontrollername0="Storage"', %{"Storage-0-0"="#{copy["disk"]}"}, %{"Storage-ImageUUID-0-0"="#{copy["id"]}"}
  exit
end
case ARGV.first(2)
when %w{list vms}
  puts %("#{copy["name"]}" {#{copy["uuid"]}}) if copy
  puts %("#{vm.fetch("name")}" {#{vm.fetch("uuid")}}) if vm
when %w{list hdds}
  puts "UUID: #{copy["id"]}\nParent UUID: base\nLocation: #{copy["disk"]}\n\n" if copy
  media.each { |id, path| puts "UUID: #{id}\nParent UUID: base\nLocation: #{path}\n\n" }
else
  case ARGV.first
  when "export"
    appliance = argument("--output")
    disk = File.join(File.dirname(appliance), "boot.vmdk")
    File.binwrite(disk, File.binread(vm.fetch("disks").fetch("Storage-0-0")))
    File.write(appliance, <<~XML)
      <Envelope xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/2">
        <References><File ovf:href="boot.vmdk" ovf:size="#{File.size(disk)}"/></References>
      </Envelope>
    XML
  when "import"
    exit if ARGV.include?("--dry-run")
    abort "expected VDI import" unless argument("--options") == "importtovdi"

    boot = File.join(argument("--basefolder"), "boot.vdi")
    disk = File.join(File.dirname(ARGV.fetch(1)), "boot.vmdk")
    File.binwrite(boot, File.exist?(disk) ? File.binread(disk) : "boot disk")
    media[SecureRandom.uuid] = boot
    vm = { "name" => argument("--vmname"), "state" => "poweroff", "uuid" => SecureRandom.uuid,
           "disks" => { "Storage-0-0" => boot, "Storage-1-0" => File.expand_path("external.vdi") } }
    File.open("imports.log", "a") { |log| log.puts(vm.fetch("uuid")) }
  when "snapshot"
    if vm.key?("snapshot_disks")
      puts 'SnapshotName="snapshot with foreign disk"'
    else
      puts "This machine does not have any snapshots"
      exit 1
    end
  when "showvminfo"
    puts %{name="#{vm.fetch("name")}"}
    puts %{platformArchitecture="#{vm.fetch("platform", "ARM")}"}, 'longmode="on"'
    puts %{VMState="#{vm.fetch("state")}"}
    puts 'storagecontrollername0="Storage"', 'storagecontrollertype0="VirtioSCSI"', 'storagecontrollermaxportcount0="3"'
    puts %{storagecontrollerportcount0="#{vm.fetch("ports", 2)}"}
    vm.fetch("disks").each do |slot, path|
      puts %{"#{slot}"="#{path}"}
      puts %{"#{slot.sub(/-\d+-\d+$/, '-ImageUUID\&')}"="#{media.key(path)}"} if media.value?(path)
    end
    puts %{Forwarding(0)="#{vm.fetch("forwarding")}"} if vm.key?("forwarding")
  when "showmediuminfo"
    id = media.key(ARGV.fetch(2)) || ARGV.fetch(2)
    puts "Parent UUID: base", "Storage format: vdi"
    if copy && ARGV.fetch(2) == copy["disk"]
      puts "Type: normal (base)", "In use by VMs: copy (UUID: #{copy["uuid"]})"
      exit
    end
    abort "unexpected disk" unless vm.fetch("disks").value?(media.fetch(id))

    puts "Type: normal (base)"
    puts "In use by VMs: #{vm.fetch("name")} (UUID: #{vm.fetch("uuid")})"
    foreign = vm.fetch("foreign_attachments", {})[id]
    puts "               Foreign (UUID: #{foreign})" if foreign
  when "storagectl"
    vm["ports"] = Integer(argument("--portcount"))
  when "createmedium"
    path = argument("--filename")
    abort "disk already exists" if File.exist?(path)
    File.write(path, argument("--size"))
    media[SecureRandom.uuid] = path
  when "storageattach"
    slot = "#{argument("--storagectl")}-#{argument("--port")}-#{argument("--device")}"
    id = argument("--medium")
    if id == "none"
      vm.fetch("disks").delete(slot)
    else
      if File.exist?("fail-attach-once")
        File.delete("fail-attach-once")
        abort "simulated attach failure"
      end
      abort "occupied slot" if vm.fetch("disks").key?(slot)
      abort "invalid port" if Integer(argument("--port")) >= vm.fetch("ports", 2)
      vm.fetch("disks")[slot] = media.fetch(id)
    end
  when "modifyvm"
    vm["forwarding"] = argument("--nat-pf1")
  when "startvm"
    vm["state"] = "running"
  when "controlvm"
    vm["state"] = "poweroff"
  when "unregistervm"
    if File.exist?("fail-unregister-once")
      File.delete("fail-unregister-once")
      abort "simulated unregister failure"
    end
    (vm.fetch("disks").values + vm.fetch("snapshot_disks", [])).uniq.each do |disk_path|
      File.delete(disk_path)
      media.delete(media.key(disk_path))
    end
    File.delete("vm.json")
    vm = nil
  when "closemedium"
    File.delete(media.delete(ARGV.fetch(2))) if ARGV.include?("--delete")
  else
    abort "Unexpected command #{ARGV.inspect}"
  end
end
File.write("vm.json", JSON.generate(vm)) if vm
File.write("media.json", JSON.generate(media))

import hashlib, json, os, re, socket, subprocess, tarfile, tempfile, time
from pathlib import Path
from xml.etree import ElementTree as ET

root = Path(tempfile.mkdtemp(prefix="vbox-img07-", dir=os.environ["RUNNER_TEMP"]))
registry = root / "registry"
registry.mkdir()
env = os.environ | {"VBOX_USER_HOME": str(registry)}
box = Path(os.environ["IMG07_BOX"])
kitchen_path = Path(os.environ["GEM_HOME"]) / "bin/kitchen"
source, imports = root/"source", root/"imports"
source.mkdir()
imports.mkdir()
source_name = "source-linux"
names = ("alpha-linux", "beta-linux")
fixture_notes = []

def cmd(args, cwd=None, stdin=None, timeout=300):
    p = subprocess.run(args, cwd=cwd, env=env, input=stdin, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
    if p.returncode:
        raise RuntimeError(f"{args[0]} {args[1:3]} ({p.returncode})\n{p.stdout}\n{p.stderr}")
    return p.stdout

def vbox(*args):
    return cmd(["VBoxManage", *args])

def kitchen(path, *args):
    return cmd([str(kitchen_path), *args], cwd=path)

def inventory(kind="vms"):
    return vbox("list", kind).strip()

def configure(project, archive, suites, extra=None):
    driver = {"name": "virtualbox", "box": str(archive), "insert_key": False}
    driver.update(extra or {})
    data = {
        "driver":driver,
        "transport": {"name":"ssh","username":"vagrant","ssh_key":os.environ["IMG07_SSH_KEY"],"max_wait_until_ready":120},
        "provisioner":{"name":"shell"}, "suites":[{"name":s} for s in suites], "platforms":[{"name":"linux"}],
    }
    (project/"kitchen.yml").write_text(json.dumps(data))

def state_path(project, name):
    return project/".kitchen"/f"{name}.yml"

def state(project,name):
    return json.loads(cmd(["ruby","-r","yaml","-r","json","-e","puts JSON.generate(YAML.safe_load_file(ARGV.fetch(0)))",str(state_path(project,name))]))

def identity(project,name):
    saved = state(project,name)
    assert saved["hostname"] == "127.0.0.1", saved["hostname"]
    uuid, port = saved["virtualbox_uuid"], saved["port"]
    key = cmd(["/usr/bin/ssh-keyscan","-T","8","-p",str(port),"-t","ed25519","127.0.0.1"])
    wire = cmd(["/usr/bin/ssh-keygen","-lf","-"], stdin=key).split()[1]
    guest = kitchen(project, "exec", name, "-c", "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
    assert wire in guest, (wire, guest)
    record = {"uuid":uuid,"port":port,"fingerprint":wire}
    print(f"IDENTITY {name} {record}", flush=True)
    return record

def wait_stopped(uuid):
    for _ in range(60):
        if 'VMState="poweroff"' in vbox("showvminfo",uuid,"--machinereadable"):
            return
        time.sleep(1)
    raise RuntimeError(f"VM never powered off: {uuid}")

def inspect_archive(artifact, fixture_port, original_port):
    with tarfile.open(artifact) as archive:
        members = archive.getmembers()
        assert all(member.isfile() and re.fullmatch(r"[\w.-]+", member.name) for member in members), [member.name for member in members]
        print("ARCHIVE files:", [member.name for member in members], flush=True)
        raw = archive.extractfile("box.ovf").read().decode("utf-8")
        exported_metadata = json.load(archive.extractfile("metadata.json"))
    tree = ET.fromstring(raw)
    forwards, host_paths = [], []
    for node in tree.iter():
        name = node.tag.split("}")[-1]
        if name.lower() in ("forwarding", "forward", "portforwarding"):
            forwards.append((name, dict(node.attrib)))
        for field, value in node.attrib.items():
            if name != "GuestProperty" and re.search(r"(?:^|[\s=])(?:/(?!/)[^\s]+|file:/+|[A-Za-z]:\\|\\\\)", value) and not value.startswith("http"):
                host_paths.append((name, field, value))
    for path in (str(root), str(Path.home()), str(box.parent)):
        if path in raw:
            host_paths.append(("literal", "", path))
    print(f"ARCHIVE metadata: {exported_metadata}", flush=True)
    assert exported_metadata == {"provider": "virtualbox", "architecture": "amd64"}, exported_metadata
    print(f"ARCHIVE host paths: {host_paths}", flush=True)
    print(f"ARCHIVE forwarding elements: {forwards}", flush=True)
    print(f"ARCHIVE fixture ports: SSH {original_port}, extra TCP {fixture_port}", flush=True)
    assert not host_paths, host_paths
    assert not forwards, forwards

def cleanup():
    errors = []
    for project, instance_names in ((imports,names),(source,[source_name])):
        if not (project/"kitchen.yml").exists():
            continue
        for name in instance_names:
            try:
                print(kitchen(project,"destroy",name),end="",flush=True)
                saved = state_path(project,name)
                assert not saved.exists() and not saved.is_symlink(), saved
            except Exception as error:
                errors.append(str(error))
    vm_inventory, disk_inventory = inventory(), inventory("hdds")
    print(f"FINAL inventory VMs={vm_inventory!r} disks={disk_inventory!r} errors={errors!r}",flush=True)
    assert not (vm_inventory or disk_inventory or errors)
    for project in (imports,source):
        assert not list((project/".kitchen").glob("virtualbox-*"))

assert os.uname().machine == "x86_64"
with box.open("rb") as image:
    source_digest = hashlib.file_digest(image, "sha256").hexdigest()
print(f"Source box SHA-256: {source_digest}", flush=True)
print(f"ROOT {root}", flush=True)
print(f"VirtualBox {vbox('--version').strip()} | {kitchen(source,'version').strip()}", flush=True)
assert not inventory() and not inventory("hdds"), "Disposable registry is not empty"
print("PASS fresh inventory began with no VMs or disks", flush=True)
try:
    with socket.socket() as port_probe:
        port_probe.bind(("127.0.0.1",0))
        forward = port_probe.getsockname()[1]
    configure(source,box,["source"],{"port_forward":{"host_port":forward,"guest_port":8080}})
    print(kitchen(source,"create",source_name),end="",flush=True)
    source_identity = identity(source,source_name)
    prepare = """sudo tee /etc/systemd/system/img07-ssh-host-keys.service >/dev/null <<'UNIT'
[Unit]
Description=Generate SSH host identity for disposable IMG-07 imports
DefaultDependencies=no
After=local-fs.target
Before=ssh.service ssh.socket
ConditionPathExists=!/etc/ssh/ssh_host_ed25519_key

[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A

[Install]
WantedBy=multi-user.target
UNIT
sudo mkdir -p /etc/systemd/system/ssh.service.d /etc/systemd/system/ssh.socket.d
for unit in ssh.service ssh.socket; do
  printf '[Unit]\nRequires=img07-ssh-host-keys.service\nAfter=img07-ssh-host-keys.service\n' |
    sudo tee "/etc/systemd/system/$unit.d/50-img07-host-keys.conf" >/dev/null
done
echo 'Original netplan:'
sudo cat /etc/netplan/*.yaml
sudo touch /etc/cloud/cloud-init.disabled
sudo rm -f /etc/netplan/*.yaml
sudo tee /etc/netplan/90-img07.yaml >/dev/null <<'NETPLAN'
network:
  version: 2
  ethernets:
    img07:
      match:
        name: "e*"
      dhcp4: true
NETPLAN
sudo chmod 600 /etc/netplan/90-img07.yaml
sudo netplan generate &&
sudo rm -f /etc/ssh/ssh_host_* &&
sudo test ! -e /etc/ssh/ssh_host_ed25519_key &&
echo IMG07_TEMPLATE_KEYS_REMOVED"""
    preparation = kitchen(source,"exec",source_name,"-c",prepare)
    print(preparation, end="", flush=True)
    assert "IMG07_TEMPLATE_KEYS_REMOVED" in preparation
    vbox("controlvm",source_identity["uuid"],"acpipowerbutton")
    wait_stopped(source_identity["uuid"])
    vbox("modifyvm", source_identity["uuid"],
         "--vrde-property", f"Security/ServerCertificate={root}/fixture-server-cert.pem",
         "--vrde-property", f"Security/ServerPrivateKey={root}/fixture-server-key.pem")
    before_info = vbox("showvminfo",source_identity["uuid"],"--machinereadable")
    assert 'firmware="BIOS"' in before_info, before_info
    assert 'platformArchitecture="x86"' in before_info and 'longmode="on"' in before_info, before_info
    print("PASS source VM uses BIOS firmware", flush=True)
    print("SOURCE attached media and controller entries:", flush=True)
    for entry in before_info.splitlines():
        match = re.match(r'^(CfgFile|NvramFile|storagecontrollername[0-9]+|"[^"]+-[0-9]+-[0-9]+")="(.*)"$', entry)
        if match:
            path = Path(match[2])
            print(f"{entry} file_exists={path.is_file()} resolved={path.resolve()}", flush=True)
    cfg = Path(re.search(r'^CfgFile="([^"]+)"$', before_info, re.M)[1])
    before_config = cfg.read_bytes()
    before_state = state_path(source,source_name).read_bytes()
    assert f"{forward},,8080" in before_info and f"{source_identity['port']},,22" in before_info
    assert b"Security/ServerCertificate" in before_config and b"Security/ServerPrivateKey" in before_config
    print(kitchen(source,"package",source_name),end="",flush=True)
    assert cfg.read_bytes() == before_config
    assert state_path(source,source_name).read_bytes() == before_state
    assert vbox("showvminfo",source_identity["uuid"],"--machinereadable") == before_info
    print("PASS source VM configuration, inventory and Kitchen state unchanged",flush=True)
    artifact = source/f"{source_name}.box"
    with artifact.open("rb") as handle:
        before = hashlib.file_digest(handle, "sha256").hexdigest()
    inspect_archive(artifact,forward,source_identity["port"])
    configure(imports,artifact,["alpha","beta"])
    for name in names:
        try:
            print(kitchen(imports,"create",name),end="",flush=True)
        except Exception:
            log = imports/".kitchen/logs"/f"{name}.log"
            if log.is_file():
                print("\n".join(log.read_text().splitlines()[-35:]), flush=True)
            if state_path(imports,name).is_file():
                saved = state(imports,name)
                uuid = saved.get("virtualbox_uuid")
                if uuid:
                    info = vbox("showvminfo",uuid,"--machinereadable")
                    print("\n".join(line for line in info.splitlines() if line.startswith(("VMState=", "firmware=", "Forwarding", "GuestAdditions"))), flush=True)
                    try: vbox("controlvm",uuid,"screenshotpng",str(Path(os.environ["RUNNER_TEMP"])/"img07-boot.png"))
                    except RuntimeError as error: print(error,flush=True)
            raise
    first = {name:identity(imports,name) for name in names}
    for key in ("uuid","port","fingerprint"):
        assert first[names[0]][key] != first[names[1]][key], key
    assert all(item["uuid"] != source_identity["uuid"] and item["fingerprint"] != source_identity["fingerprint"] for item in first.values())
    print("PASS two independent imports",flush=True)
    for name in names:
        print(kitchen(imports,"create",name),end="",flush=True)
        assert identity(imports,name) == first[name]
    print("PASS repeat create retained both identities and endpoints",flush=True)
    print(kitchen(imports,"destroy",names[0]),end="",flush=True)
    assert not state_path(imports,names[0]).exists() and first[names[0]]["uuid"] not in inventory()
    print(kitchen(imports,"create",names[0]),end="",flush=True)
    rebuilt = identity(imports,names[0])
    for key in ("uuid","fingerprint"):
        assert rebuilt[key] not in (first[names[0]][key],first[names[1]][key],source_identity[key]), key
    assert identity(imports,names[1]) == first[names[1]]
    with artifact.open("rb") as handle:
        assert hashlib.file_digest(handle, "sha256").hexdigest() == before
    print("PASS rebuild changed one UUID and fingerprint; peer and archive unchanged",flush=True)
finally:
    cleanup()
with box.open("rb") as image:
    assert hashlib.file_digest(image, "sha256").hexdigest() == source_digest
print("PASS original public box checksum unchanged", flush=True)
print(f"PORTABILITY {'; '.join(fixture_notes) if fixture_notes else 'no host paths or forwarding elements found'}",flush=True)

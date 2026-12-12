# kitchen-virtualbox

Run Test Kitchen against disposable Linux and Windows VirtualBox guests. This
driver uses VirtualBox 7.2's `VBoxManage`, Test Kitchen's box library and
Kitchen's SSH or WinRM transport.

Install VirtualBox 7.2 on the host. In your Kitchen project's `Gemfile`, add
`gem "kitchen-virtualbox"` and run `bundle install`. Set `driver.name` to
`virtualbox` in `kitchen.yml`.

```yaml
driver:
  name: virtualbox
  box_manifest: /Volumes/nfs/bentox_boxes/manifest.json

platforms:
  - name: ubuntu-24.04
    driver:
      box:
        name: bento/ubuntu-24.04
        version: "202510.26.0"
```

Kitchen selects the VirtualBox archive for the host architecture and verifies
its size and SHA-256 before importing `box.ovf`. A trusted local `.box` path can
also be used directly. The archive should contain one appliance. Kitchen
rejects a local box marked `arm64` or `amd64` before import if it does not
match the host. Older provider-only boxes still work.

For Linux, the driver boots the imported VM headless and forwards its SSH port to a
loopback port. Bento bootstrap uses the guest's `vagrant` account and
VirtualBox Guest Additions to install a per-instance key. With an image that
already has credentials, configure `transport.ssh_key` or
`transport.password`. Set `insert_key: false` to leave key setup to the image.
The `vboxmanage` driver option can point to a binary outside `PATH`.

Set `driver.cpus` to the number of virtual processors and `driver.memory` to
guest RAM in MB when importing a VM or starting a registered-source clone. Both settings accept positive
integers within VirtualBox 7.2's limits (1–64 CPUs and 4–2,097,152 MB).
Omit either setting to retain the corresponding value from the image.
Run `kitchen destroy` followed by
`kitchen create` to change the hardware of an existing Kitchen VM.

Set `driver.disk_size_mib` to a positive integer to attach an unformatted,
dynamically allocated VDI before boot. For example, `disk_size_mib: 512` adds
a 512 MiB test disk in a free slot on the imported appliance. The option is
omitted by default. Recreate an existing instance to add the disk or change its
size. On destroy, Kitchen verifies disk ownership before deleting media and
preserves unrelated attached disks. Destroy stops if the VM has snapshots,
which may reference other disks. Review and remove the snapshots in VirtualBox
before retrying. Kitchen preserves disks from older state files that lack
recorded media identities.

After adding a provisioner and suite, run `bundle exec kitchen test` from the
Kitchen project. This driver requires Test Kitchen 4.2 or newer for the
shared box catalog and cache API.
Set `TEST_KITCHEN_PATH` to use another compatible local checkout.

Catalog-backed boxes are copied to the local Kitchen cache. Use
`kitchen box prune --dry-run` to see unused archives and their size. Run
`kitchen destroy` to release a VM's cache lease.

## Download a remote box

With a Test Kitchen version that supports direct box URLs, set
`driver.box_url` on the platform that uses the archive. Kitchen downloads
the VirtualBox `.box` before importing it. Add `driver.box_sha256` if you
have an expected checksum.

```yaml
driver:
  name: virtualbox

platforms:
  - name: ubuntu-24.04
    driver:
      box_url: https://boxes.example.org/ubuntu-24.04-virtualbox-arm64.box
```

A shared `driver.box_url_template` can build URLs from per-platform
settings such as `box_version`. Use a platform's `box_url` to override
the template. See the [Test Kitchen box documentation](https://kitchen.ci/docs/commands/box/)
for the template variables and shared server settings.

## Windows over WinRM

Use a trusted Windows VirtualBox `.box` with one enabled network adapter,
an enabled WinRM listener and firewall rule, and a test account that can run
PowerShell remoting. The box must boot headless on the host architecture.
For example, use Windows Server 2022 x86-64 on a supported x86-64 host, or
Windows 11 Arm64 on an Apple silicon Mac. See Oracle's
[host and guest combinations](https://docs.oracle.com/en/virtualization/virtualbox/7.2/user/Introduction.html).

To prepare a private smoke box on an Apple silicon Mac, install Windows 11 Pro
from the [Microsoft Arm64 ISO](https://www.microsoft.com/en-us/software-download/windows11arm64)
in a Windows 11 Arm VM with one NAT adapter. Use a dedicated local
administrator with a unique password. From elevated Windows PowerShell,
enable the WinRM listener with `Enable-PSRemoting -Force -SkipNetworkProfileCheck`.
Keep the source on NAT without port forwards. Use the example's default
`negotiate` transport and leave WinRM Basic authentication and unencrypted
messages disabled. Detach the ISO and shut Windows down before exporting.

Export into a new private directory and archive the OVF and its accompanying
files. Keep the resulting box local because its disk contains the test account.

```sh
VBoxManage export W11-ARM-SMOKE --output box.ovf
printf '%s\n' '{"provider":"virtualbox"}' > metadata.json
tar -czf windows-arm64.box -- metadata.json box.ovf *.vmdk
```

Set `transport.name: winrm` and supply the image's credentials through
Kitchen configuration. The driver uses NAT on the first adapter and replaces
its imported port forwards with a WinRM forward bound to `127.0.0.1`. Kitchen
chooses the guest port from the transport configuration (5985 for the default
HTTP listener, 5986 for SSL, or `transport.port` for a custom listener).
The image supplies authentication and listener settings.

The Windows smoke suite writes and checks a marker file over WinRM. Set these
environment variables and run it from the driver checkout.

- `KITCHEN_VIRTUALBOX_WINDOWS_BOX` is the absolute path to the Windows box.
- `KITCHEN_WINRM_USERNAME` and `KITCHEN_WINRM_PASSWORD` are the image credentials.
- `KITCHEN_WINRM_TRANSPORT` optionally selects `ssl`. Use a certificate trusted
  by Ruby on the host and valid for the loopback IP address `127.0.0.1`.
  Keep `transport.no_ssl_peer_verification: false` explicit in your Kitchen
  configuration to verify the server certificate.
- `KITCHEN_WINRM_PORT` optionally supplies a non-default guest listener port.
- `VBOXMANAGE` optionally selects the VirtualBox executable.

```sh
bundle install
cd examples/windows
bundle exec kitchen test --destroy always
```

To check recovery, export a disposable copy of the smoke box with the WinRM
service disabled (`Set-Service WinRM -StartupType Disabled` in elevated
PowerShell). Run `bundle exec kitchen create` with the normal credentials and
wait for readiness to fail. Open the imported clone in the VirtualBox console
and run the following in elevated PowerShell.

```powershell
Set-Service WinRM -StartupType Manual
Start-Service WinRM
winrm enumerate winrm/config/listener
```

Check that the expected listener is present, then rerun
`bundle exec kitchen create` to reconnect to the same VM. Run
`bundle exec kitchen converge`, `bundle exec kitchen verify` and
`bundle exec kitchen destroy`. To test cleanup after a listener outage, run
`bundle exec kitchen destroy` immediately after the failed create. Destroy
the VM before changing the configured transport or guest listener port.

### Live Windows CI

GitHub Actions runs the live smoke on pushes to `main` that change the Windows
example, driver, runtime dependencies or live workflow. For a pull request,
use **Run workflow** and select a branch in the upstream repository. While
the workflow is being introduced, a matching push to `codex/virtualbox-winrm`
with `[winrm-smoke]` in its head commit message also opts in.

The job checks hardware virtualisation and starts a probe VM on hosted Ubuntu
x86-64 before downloading the
[Windows Server 2022 amd64 VirtualBox box](https://vagrantcloud.com/gusztavvargadr/boxes/windows-server-2022-standard/versions/2607.0.0/providers/virtualbox/amd64/vagrant.box).
The catalogue SHA-256 is:

```text
3fa63a1d7dd6ff40e679ed0e968613a7da5b280ecef264e53edd3e0f514636d9
```

The workflow uses the publisher's public test account on an ephemeral runner.
For a different trusted box, set both repository variables
`KITCHEN_WINDOWS_BOX_URL` and `KITCHEN_WINDOWS_BOX_SHA256` and set the
`KITCHEN_WINRM_USERNAME` and `KITCHEN_WINRM_PASSWORD` secrets if needed.
The script validates the archive and guest architecture, requires WinRM to
reject an incorrect password, and destroys the guest after either outcome.

## Clone a registered VirtualBox VM

```yaml
driver:
  name: virtualbox
  source_vm: Ubuntu 24.04 template
```

Set `source_vm` to the exact name or UUID of a registered, powered-off VM
instead of setting `box`. Keep the source powered off while Kitchen creates
the full clone. Kitchen starts the clone and removes only the clone on
`kitchen destroy`. If VirtualBox leaves files after a failed clone, run
`kitchen destroy` before retrying.

For templates without the Bento guest bootstrap setup, configure
`transport.ssh_key` or `transport.password` for an existing SSH user.

Use a trusted template with test data and credentials. The clone copies the
guest disk, including any credentials stored in it. Kitchen removes inherited
shared folders, disables extra network adapters, USB controllers, remote
display, clipboard sharing and drag-and-drop, and configures loopback SSH
forwarding. Review any other host integrations on the template before using it.

### Linked clones

```yaml
driver:
  name: virtualbox
  source_vm: Ubuntu 24.04 template
  source_snapshot: clean install
```

Set `source_snapshot` to an existing snapshot name or UUID from the registered
source VM. Use a trusted snapshot taken while the VM was powered off, and keep
the source powered off during creation. If the snapshot is missing or contains
saved runtime state, select a powered-off snapshot or create one in VirtualBox
before retrying. Use the snapshot UUID if names are duplicated.

Linked clones require `source_vm`. To use a box archive or catalog entry,
remove `source_snapshot` and `source_vm` and configure the box source.
Omit `source_snapshot` to make a full clone of the registered VM.

The clone writes to its own differencing disks and depends on the source
snapshot's disk chain. Keep the source VM, snapshot and disks in place until
all linked clones have been destroyed. `kitchen destroy` removes the clone
and its files. Run it before changing the source or snapshot for an existing
Kitchen instance or cleaning up a failed creation.

## Networking

By default, Kitchen uses a random loopback TCP port to reach the guest over SSH.
Private networks require the SSH transport.
To expose another guest TCP service on the host and connect guests on a private
VirtualBox internal network, configure either or both options:

```yaml
driver:
  name: virtualbox
  port_forward:
    host_port: 18080
    guest_port: 8080
  private_network: project-test
  private_address: 192.0.2.31/24
```

- `port_forward` binds one additional TCP port on `127.0.0.1`. Use a free host
  port for each VM that forwards a service. The service must listen on the
  guest's NAT interface.
- `private_network` attaches a second adapter to a VirtualBox internal
  network. Other VMs attached to the same named network can communicate. Pick
  a project-specific name and give each guest a distinct address on a subnet
  separate from the guest's NAT subnet.
- `private_address` requires `private_network` and assigns an IPv4 CIDR address
  to that adapter. Kitchen applies it over SSH after boot. It requires a Linux
  guest with `ip` and either root SSH access or passwordless `sudo` for `ip`.
  The address is runtime-only. After an independent guest reboot, rerun
  `kitchen create` to restore it. With the address omitted, the guest must
  already configure its private adapter.

SSH continues to use the first adapter and its loopback NAT forward.
By default, imported VMs retain their secondary adapters and registered-source
clones have secondary adapters disabled. With
`private_network` configured, Kitchen replaces adapter 2's attachment and
disables adapters 3–8 so inherited connections cannot bypass the private network.
To change private networking for an existing VM or change forwarding while it
is running, run `kitchen destroy` followed by `kitchen create`. Bridged
networking, host-only adapters, IPv6 configuration and UDP forwarding are
unsupported.

## Packaging an instance

Shut down the guest completely, then run `kitchen snapshot export INSTANCE`
to create `INSTANCE.box` in the Kitchen root. With Test Kitchen 4.2, use
`kitchen package INSTANCE`. The source VM stays powered off and
registered with its original disks and SSH access. Packaging preserves any
existing output file. Set `driver.box` to the new archive to create another
instance.

When Kitchen generated an SSH key during bootstrap, packaging boots an
independent copy with networking and host sharing disabled. It removes the
recorded public key from each affected account's `~/.ssh/authorized_keys`,
verifies the key is absent, shuts the copy down cleanly and restores the
copy's hardware settings for export. The boot requires working VirtualBox
Guest Additions and access to the recorded guest accounts with their bootstrap
password. An unavailable account, changed home or unverifiable key file
prevents packaging. If a key update fails, retry packaging with a fresh copy.
If cleanup fails, the error identifies the retained copy. Inspect it and
resolve the leftover VM and files before retrying, replacing a missing
instance or running `kitchen destroy`.

Instances with a recorded history of no Kitchen key injection export while
powered off. Use `driver.insert_key: false` with your own SSH credentials to
create such an instance. Recreate older instances with ambiguous key history
before packaging.

The archive includes the guest's contents, including operator-installed SSH
keys and any credentials or data you placed in the guest or inherited from the
input box. Packaging requires standalone VDI disks attached only to the source
VM and a VM without connected optical media or shared folders. Kitchen checks
each disk against its recorded identity before export and again before
publishing. Recreate an older instance that lacks disk ownership records.

Packaging also requires portable virtual hardware. Remove host-connected serial
ports, host or external TPM settings, and custom firmware logos before export.
The exported box omits source NAT forwarding rules and remote-display
certificate and key paths.

### Prepare SSH host identities

Prepare the template to generate missing SSH host keys on its first **networked**
boot, before SSH starts. The temporary export copy boots without network
adapters. An unconditional first-boot generator can give every import the
same host key. For guests with injected keys, export stops if the copy still
has standard OpenSSH private host keys (`/etc/ssh/ssh_host_*_key`) or Kitchen
cannot inspect that directory. Kitchen leaves host keys untouched. Check any
custom host key locations separately. Powered-off exports without key injection
cannot inspect the guest.

See [the Ubuntu preparation and verification steps](TESTING.md#reusable-virtualbox-images)
before distributing an image.

## Publish a verified VirtualBox image to Cinc Boxes

Use Test Kitchen 5 with publication locking, successful verification hooks
and the shared Cinc Boxes client. Add the following options to your existing
VirtualBox driver. Use a dedicated, unpublished version for this one variant.

```yaml
driver:
  name: virtualbox
  publish_url: https://boxes.example.org
  publish_box: team/ubuntu
  publish_version: "1.2.3"
```

Set `KITCHEN_CINC_BOXES_TOKEN` in the publishing process environment to a
credential for the target namespace. Use the registry's HTTPS origin.
Keep the token out of Kitchen configuration, guest provisioning and logs.

1. Prepare a disposable Linux guest with Guest Additions, SSH and the default
   Kitchen key injection. Install a separate operator public key for consumers.
   Follow [the SSH host identity steps](TESTING.md#reusable-virtualbox-images).
   Remove any secrets or sensitive guest data before distribution.
2. Run `kitchen verify INSTANCE`. Seal the guest by removing its standard host
   keys after configuring regeneration, then shut it down cleanly. Wait for
   VirtualBox to report `poweroff`. The driver leaves the source stopped.
3. Run `kitchen publish INSTANCE`. Kitchen removes its generated SSH access
   from an isolated copy, uploads a private native box and reads the exact
   release back through the public registry. Success reports the box, version,
   `virtualbox/arm64` or `virtualbox/amd64` from the VM and the metadata URL.
   Local snapshot export remains independent of publication.
4. Consume the release in a new project with the operator key in its SSH
   transport and an empty cache.

```yaml
driver:
  name: virtualbox
  box_registry: https://boxes.example.org
  box:
    name: team/ubuntu
    version: "1.2.3"
  insert_key: false
```

For `kitchen build INSTANCE`, automate preparation and use `post_verify`
hooks to seal the guest and wait for shutdown. Build replaces any prior
instance, then destroys the new source after successful publication. Without
these hooks, a running guest fails the publication check.

After an ambiguous upload or download failure, retry `kitchen publish` with
the same instance, verification and destination. Kitchen keeps the private
archive in the instance directory, checks its identity, size and SHA-256
and reconciles an already active release. Reverification requires a new
version if the previous export is pending. Destroy and replacement discard
recorded exports. Unknown or changed archives block cleanup. Inspect the
reported paths and move unexpected files aside before retrying.

## Shared folders

Use `driver.synced_folders` to mount host directories in a Linux
guest. Each entry gives the host directory and the absolute guest mount path.
Relative host paths resolve from the Kitchen project directory. Shares are
writable by default. Set `readonly: true` on any share that should allow only reads.
Set `create: true` to create a missing host directory and `disabled: true` to
skip a share. Use `%{instance_name}` in a host path for per-instance directories.
Use a dedicated directory for writable shares to keep Kitchen's state outside
the guest's write access.

```yaml
driver:
  name: virtualbox
  synced_folders:
    - ["./fixtures", "/mnt/fixtures", { readonly: true }]
    - ["./results", "/mnt/results"]
```

Install VirtualBox Guest Additions with automount support in the guest. Use
root or the permissions provided by the guest's `vboxsf` group to access
the mounts. Run `kitchen destroy` and `kitchen create` to apply share changes
to an existing instance. Destroy removes the VM and preserves the shared
host directories and their contents.

## Restore a snapshot

Create the instance with `kitchen create` and use its `virtualbox_uuid` from
`.kitchen/INSTANCE.yml` as `VM_UUID` below. Write a marker in the guest, then
shut the guest down cleanly before taking the snapshot.

```sh
bundle exec kitchen exec INSTANCE -c 'echo baseline > ~/snapshot-marker'
```

```sh
VBoxManage snapshot VM_UUID take baseline
VBoxManage snapshot VM_UUID list --machinereadable
VBoxManage startvm VM_UUID --type headless
```

Once SSH is ready, change the marker and shut the guest down cleanly again.

```sh
bundle exec kitchen exec INSTANCE -c 'echo changed > ~/snapshot-marker'
```

Use the listed snapshot UUID as `SNAPSHOT_UUID` to restore the guest disk.

```sh
bundle exec kitchen-virtualbox-restore INSTANCE SNAPSHOT_UUID
bundle exec kitchen create INSTANCE
```

Once SSH is ready, verify that the guest contains the original marker.

```sh
bundle exec kitchen exec INSTANCE -c 'grep -qx baseline ~/snapshot-marker'
```

Run the restore command from the Kitchen project and supply the exact Kitchen
instance name and VirtualBox snapshot UUID. The command checks which VM Kitchen
owns and requires both the VM and the snapshot to be powered off. An unknown
snapshot UUID leaves the VM and Kitchen state untouched. Restore rolls back
guest disks and VM settings, including SSH forwarding, to the chosen snapshot.
Restore refuses a snapshot that would reintroduce or change a shared folder
using a Kitchen-generated name. Older snapshots can contain mappings that
Kitchen no longer records as owned.

The restore command leaves the VM off and invalidates Kitchen's saved SSH
endpoint. Run `kitchen create INSTANCE` to refresh the forwarding rule and SSH
credentials and reapply the configured shared folders before using
`kitchen exec` or `kitchen login`. If restore is interrupted, retry it while the
guest is powered off, or run `kitchen create` to reconnect to the guest in its
current state. Avoid concurrent lifecycle commands for the same instance. `kitchen destroy` requires the VM to have no snapshots. Remove them in
VirtualBox before destroying the instance.

## Status and diagnostics

Run `kitchen list --live` to see the state reported by VirtualBox for each
managed VM. Add `--probe` to check transport connectivity as well.
Run `kitchen doctor` to check host access and the configured VM source before
creating an instance. These checks read the provider and local configuration
without starting or modifying VMs.

## Apache smoke tests

Mount the NAS or set `KITCHEN_BOX_MANIFEST` to a manifest containing the
pinned Bento Ubuntu 24.04 box for your platform. Alternatively, set
`KITCHEN_VIRTUALBOX_UBUNTU_BOX` to a local box archive. Install Cinc Workstation
with `cinc-cli` on `PATH` for the Cinc suite.

Run these commands from the driver checkout:

```sh
bundle install
bundle exec ruby examples/apache2/run.rb test cinc --destroy always
bundle exec ruby examples/apache2/run.rb test puppet --destroy always
bundle exec ruby examples/apache2/run.rb test ansible --destroy always
```

Each suite creates its own VM, provisions Apache, verifies the service is
enabled and returns HTTP 200, and destroys the VM. Cinc and Ansible also
check that a second apply makes no changes. Puppet and Ansible install their
runtimes from the Ubuntu package repositories before applying the examples.

Set `VBOXMANAGE` if the VirtualBox CLI is outside `PATH`.

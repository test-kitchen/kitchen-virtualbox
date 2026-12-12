# Testing

## Parallel VirtualBox smoke

With a local Bento Ubuntu box, run the opt-in live isolation check:

```sh
KITCHEN_VIRTUALBOX_UBUNTU_BOX=/absolute/path/to/ubuntu.box bundle exec ruby test/live/parallel_smoke.rb
```

It starts two Kitchen instances concurrently and checks their VM identities and
SSH endpoints. A third instance starts after an occupied-port failure and
retry. The two peers communicate over a named private network while the third
remains isolated on a separate network using the same subnet. All three
guests keep management SSH, and the test checks both adapter MACs against
VirtualBox. Teardown removes the instances and preserves the shared archive.
Set `VBOXMANAGE` or `KITCHEN` to select different executables. The smoke uses
temporary Kitchen state and requires a box with the Bento `vagrant` account.

## Reusable VirtualBox images

Use a disposable Bento Ubuntu 24.04 template with Guest Additions. Keep the
normal per-instance key injection enabled. Add a separate operator public
key for the imports. Verify that exporting with the existing SSH host keys
fails, leaves no box or temporary VM and preserves the stopped source.

On the disposable template, arrange for a systemd oneshot unit to run
`ssh-keygen -A` before both `ssh.socket` and `ssh.service`. Require and order
the unit from both SSH units. On the tested guest, the Ethernet device is
`eth0`. Use `ConditionPathExistsGlob=/sys/class/net/e*` so that generation
skips the isolated boot. Adapt the device match and ordering for your guest.
Disable competing generators such as cloud-init in the template. Once the
generator is installed, remove only the disposable template's standard SSH
host key pairs and shut down the guest. Keep the operator's authorised key.

1. Record the stopped source VM UUID, configuration, disk digest and Kitchen
   state. Run `kitchen snapshot export INSTANCE` or `kitchen package INSTANCE`
   on Core versions with the older command. Check that the source is unchanged
   and the temporary copy is gone. Inspect metadata and the OVF for the
   correct architecture, absence of host paths and absence of NAT forwards.
2. Use the resulting local box and the operator key for two new instances.
   Check that each accepts it, rejects the source's generated client key
   and reports a distinct VM UUID and SSH host fingerprint.
3. Repeat create and check both identities. Destroy and recreate just one
   instance. Only its identities should change. Check the box digest again.
4. Start the source and confirm that its generated client key still works.
   Destroy all disposable instances and verify that their VMs, disks and
   Kitchen state have gone.

## Test native publication

Use the prepared Ubuntu fixture above, a disposable Cinc Boxes registry
with a trusted HTTPS certificate and a test namespace. Run the suite with
`TEST_KITCHEN_PATH` pointing to Core with the Cinc Boxes client and
publication lock. Run `bundle exec rake test` to include the archive
recovery and driver tests.

1. Provision a marker in the guest and read it over SSH during verification.
   Make a local `post_verify` hook fail. Check that `kitchen publish` refuses
   the result before contacting the registry. Verify again without the
   failure and confirm the running guest also blocks publication.
2. Use a remote `post_verify` hook to seal the guest as above. In a subsequent
   local hook, read the VM UUID for `KITCHEN_INSTANCE_NAME` from the project
   state, confirm its registered name and configuration directory, request
   ACPI shutdown and wait for `poweroff`. Fail the hook if shutdown times out.
3. Record the source state, VM configuration and disk SHA-256. Return HTTP
   503 for the first archive PUT. Check the retained file's mode (0600),
   size and SHA-256 against its checkpoint. Retry the same publication and
   check that no new clone boots. Confirm the registry serves the same bytes
   without the publishing token and that the original VM and state match.
4. Use two separate empty caches to run `kitchen doctor`, `create`, `exec`
   and `destroy` against the pinned release. Verify the marker, access keys
   and distinct host identities as for local export. Check that a second
   publication to the active version fails before export.
5. Check source SSH access, destroy it and run `kitchen build` with a new
   version and the same hooks. Confirm release read-back and teardown.
   Remove the disposable registry, credentials and guest resources.

## Verify a release

The release workflow uses the organisation's `RUBYGEMS_API_KEY` secret to
publish the gem to RubyGems.org.

After Release Please creates the tag, check the release workflow's GitHub
Packages and RubyGems publication steps. Once the version is listed on
RubyGems.org, install it with Ruby 3.4 into a fresh gem home. Replace
`0.2.0` with the version being released.

```sh
GEM_HOME="$(mktemp -d)"
export GEM_HOME GEM_PATH="$GEM_HOME"
gem install kitchen-virtualbox -v 0.2.0 --no-document
ruby -e 'gem "kitchen-virtualbox", ARGV.fetch(0); require "kitchen/driver/virtualbox"' 0.2.0
```

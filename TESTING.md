# Testing

## Parallel VirtualBox smoke

With a local Bento Ubuntu box, run the opt-in live isolation check:

```sh
KITCHEN_VIRTUALBOX_UBUNTU_BOX=/absolute/path/to/ubuntu.box bundle exec ruby test/live/parallel_smoke.rb
```

It starts two Kitchen instances concurrently, checks their VM and guest
identities and SSH endpoints, tests a port collision and retry, and destroys
the disposable instances. It checks that the shared archive is unchanged.
Set `VBOXMANAGE` or `KITCHEN` to select different executables. The smoke uses
temporary Kitchen state and requires a box with the Bento `vagrant` account.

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

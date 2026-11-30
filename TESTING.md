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

Before the first public release, register a
[pending trusted publisher](https://guides.rubygems.org/trusted-publishing/pushing-a-new-gem/)
in the RubyGems account that will own the gem.

| RubyGems field | Value |
| --- | --- |
| Gem name | `kitchen-virtualbox` |
| Repository owner | `test-kitchen` |
| Repository name | `kitchen-virtualbox` |
| Workflow filename | `publish.yml` |
| Environment | `rubygems` |

Restrict the `rubygems` GitHub Actions environment to the `main` branch and
set its `RUBYGEMS_OWNER_ID` variable to the account ID shown on the Pending
Trusted Publishers page.
RubyGems converts the pending publisher after the first successful push. The
owner ID is only required for that first push.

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

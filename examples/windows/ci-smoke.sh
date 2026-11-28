#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $(uname -sm) != 'Darwin arm64' ]]; then
  echo 'The Windows ARM64 smoke test requires an Apple silicon Mac.' >&2
  exit 1
fi

: "${KITCHEN_WINDOWS_BOX_URL:?Set the verified Windows box URL}"
: "${KITCHEN_WINDOWS_BOX_SHA256:?Set the independently verified box SHA-256}"
if [[ $KITCHEN_WINDOWS_BOX_URL != https://* ||
      ! $KITCHEN_WINDOWS_BOX_SHA256 =~ ^[[:xdigit:]]{64}$ ]]; then
  echo 'An HTTPS URL and a pinned SHA-256 are required.' >&2
  exit 1
fi

: "${KITCHEN_WINRM_USERNAME:?Set the guest WinRM user}"
: "${KITCHEN_WINRM_PASSWORD:?Set the guest WinRM password}"

VBoxManage --version
config_dir=$(cd -- "$(dirname -- "$0")" && pwd)
export BUNDLE_GEMFILE="$config_dir/../../Gemfile"
scratch=$(mktemp -d)
cleanup() {
  result=$?
  trap - EXIT
  cleanup_failed=0
  if [[ -d .kitchen ]] && ! bundle exec kitchen destroy; then
    echo "Guest cleanup failed. Kitchen state remains in $scratch." >&2
    cleanup_failed=1
  fi
  if ((cleanup_failed)); then
    exit 1
  fi
  cd "$config_dir"
  rm -rf -- "$scratch"
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cd "$scratch"
cp "$config_dir/kitchen.yml" .
export KITCHEN_SMOKE_EXPECT_ARM64=1
curl --fail --silent --show-error --location --max-redirs 5 --retry 2 \
  --proto '=https' --proto-redir '=https' --output guest.box "$KITCHEN_WINDOWS_BOX_URL"
printf '%s  guest.box\n' "$KITCHEN_WINDOWS_BOX_SHA256" | shasum --algorithm 256 --check
# BSD tar accepts the archive member with or without the leading ./.
tar --fast-read -xOf guest.box metadata.json | ruby -rjson -e \
  'meta = JSON.parse(STDIN.read); abort "Unexpected box provider or architecture" unless
    meta.fetch("provider") == ARGV.fetch(0) && meta.fetch("architecture", "arm64") == "arm64"' virtualbox

export KITCHEN_VIRTUALBOX_WINDOWS_BOX="$scratch/guest.box"

bundle exec kitchen create
wrong_password=$(ruby -rsecurerandom -e 'print SecureRandom.hex(24)')
if KITCHEN_WINRM_PROBE=1 KITCHEN_WINRM_PASSWORD="$wrong_password" bundle exec kitchen exec \
  -c 'Write-Output unexpected' > rejection.log 2>&1; then
  echo 'WinRM accepted an incorrect password.' >&2
  exit 1
fi
if ! grep -Eqi '401|Unauthorized|WinRMAuthorizationError' rejection.log; then
  echo 'The incorrect-password probe failed before WinRM rejected authentication.' >&2
  exit 1
fi
echo 'WinRM rejected the incorrect password.'

bundle exec kitchen converge
bundle exec kitchen verify
# The EXIT trap always destroys the Kitchen instance and propagates cleanup failures.

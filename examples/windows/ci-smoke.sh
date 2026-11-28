#!/usr/bin/env bash
set -euo pipefail
umask 077

case "$(uname -m)" in
  x86_64) host_arch=amd64; windows_arch=AMD64 ;;
  arm64|aarch64) host_arch=arm64; windows_arch=ARM64 ;;
  *) echo 'The Windows smoke test requires x86-64 or ARM64.' >&2; exit 1 ;;
esac
: "${KITCHEN_WINDOWS_BOX_ARCH:=$host_arch}"
if [[ $KITCHEN_WINDOWS_BOX_ARCH != "$host_arch" ]]; then
  echo 'The box and host architectures must match.' >&2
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
guest_uuid() {
  sed -n 's/^virtualbox_uuid: //p' .kitchen/smoke-windows.yml
}

forwarded_port() {
  sed -nE 's/^Forwarding\([0-9]+\)="kitchen-winrm,tcp,127\.0\.0\.1,([0-9]+),,[0-9]+"/\1/p'
}

diagnose_guest() {
  local uuid info endpoint
  uuid=$(guest_uuid 2>/dev/null)
  if [[ ! $uuid =~ ^[[:xdigit:]-]{36}$ ]]; then
    return
  fi
  info=$(VBoxManage showvminfo "$uuid" --machinereadable)
  printf '%s\n' "$info" | grep -E '^(VMState|ostype|nic1|nictype1|Forwarding\([0-9]+\))=' || true
  VBoxManage guestproperty get "$uuid" /VirtualBox/GuestInfo/OS/Product || true
  VBoxManage guestproperty get "$uuid" /VirtualBox/GuestInfo/Net/0/V4/IP || true
  endpoint=$(forwarded_port <<< "$info")
  if [[ $endpoint =~ ^[0-9]+$ ]]; then
    curl --noproxy '*' --max-time 5 -sS -o /dev/null -w 'WinRM HTTP status: %{http_code}\n' \
      "http://127.0.0.1:$endpoint/wsman" || true
  fi
  printf '%s\n' "$KITCHEN_WINRM_PASSWORD" > diagnostic-password
  VBoxManage guestcontrol "$uuid" run --username "$KITCHEN_WINRM_USERNAME" \
    --passwordfile "$scratch/diagnostic-password" --timeout 15000 \
    --exe 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -- \
    powershell.exe -NoProfile -Command 'Get-Service WinRM; winrm enumerate winrm/config/listener' || true
  rm -f diagnostic-password
}

cleanup() {
  result=$?
  trap - EXIT
  if ((result != 0)); then
    grep -h 'ERROR.*Class:' .kitchen/logs/smoke-windows.log 2>/dev/null || true
    diagnose_guest || true
  fi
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
export KITCHEN_SMOKE_EXPECT_ARCH="$windows_arch"
for attempt in 1 2 3; do
  if curl --fail --silent --show-error --location --max-redirs 5 --continue-at - \
    --proto '=https' --proto-redir '=https' --output guest.box "$KITCHEN_WINDOWS_BOX_URL"; then
    break
  fi
  if ((attempt == 3)); then
    echo 'Could not download the complete Windows box.' >&2
    exit 1
  fi
  sleep 5
done
printf '%s  guest.box\n' "$KITCHEN_WINDOWS_BOX_SHA256" | shasum --algorithm 256 --check
# BSD tar accepts the archive member with or without the leading ./.
archive_tar=tar
if command -v bsdtar >/dev/null; then
  archive_tar=bsdtar
fi
"$archive_tar" -xOf guest.box metadata.json | ruby -rjson -e \
  'meta = JSON.parse(STDIN.read); abort "Unexpected box provider or architecture" unless
    meta.fetch("provider") == "virtualbox" && meta.fetch("architecture") == ARGV.fetch(0)' "$host_arch"

export KITCHEN_VIRTUALBOX_WINDOWS_BOX="$scratch/guest.box"

if ! bundle exec kitchen create; then
  # Generalised Windows boxes can start WinRM after the first HTTP read times out.
  grep -q 'Class: HTTPClient::ReceiveTimeoutError' .kitchen/logs/smoke-windows.log
  original_uuid=$(guest_uuid)
  port=$(VBoxManage showvminfo "$original_uuid" --machinereadable | forwarded_port)
  [[ $port =~ ^[0-9]+$ ]]
  echo 'Waiting for Windows first boot to start WinRM on the existing guest.'
  deadline=$((SECONDS + 480))
  until curl --noproxy '*' --max-time 3 --silent --output /dev/null "http://127.0.0.1:$port/wsman"; do
    if ((SECONDS >= deadline)); then
      echo 'The WinRM endpoint did not answer within eight minutes of the first read timeout.' >&2
      exit 1
    fi
    sleep 5
  done
  bundle exec kitchen create
  [[ $(guest_uuid) == "$original_uuid" ]]
fi
bundle exec kitchen converge
bundle exec kitchen verify

port=$(VBoxManage showvminfo "$(guest_uuid)" --machinereadable | forwarded_port)
[[ $port =~ ^[0-9]+$ ]]
wrong_password=$(ruby -rsecurerandom -e 'print SecureRandom.hex(24)')
status=$(curl --noproxy '*' --max-time 10 --silent --show-error \
  --ntlm --user "$KITCHEN_WINRM_USERNAME:$wrong_password" \
  --header 'Content-Type: application/soap+xml;charset=UTF-8' --data-binary '' \
  --output /dev/null --write-out '%{http_code}' "http://127.0.0.1:$port/wsman")
if [[ $status != 401 ]]; then
  echo "Expected HTTP 401 from WinRM for an incorrect password, got $status." >&2
  exit 1
fi
echo 'WinRM rejected the incorrect password with HTTP 401.'
# The EXIT trap always destroys the Kitchen instance and propagates cleanup failures.

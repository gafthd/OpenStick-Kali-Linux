#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"

usage() {
    cat <<EOF
Usage:
  $(basename "$0") [--help]

Informational only: prints current addressing, default route, the Wi-Fi
subnet derived from wlan0, and copy-paste pivot commands to run FROM YOUR
WORKSTATION (ssh/sshuttle/proxychains4 live there, not on the stick).
Makes no changes to the device.
EOF
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi
if [ "$#" -gt 0 ]; then
    echo "error: unknown argument: $1" >&2
    usage >&2
    exit 2
fi

echo "=== Addresses (ip -4 -br addr) ==="
ip -4 -br addr 2>/dev/null || true
echo
echo "=== Default route ==="
default_route="$(ip -4 route show default 2>/dev/null || true)"
if [ -n "$default_route" ]; then
    printf '%s\n' "$default_route"
else
    echo "(no IPv4 default route)"
fi
echo

WIFI_SUBNET="$(ip -4 route show dev wlan0 2>/dev/null | awk '{
    for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) {
            print $i; exit
        }
    }
}' || true)"
if [ -z "$WIFI_SUBNET" ]; then
    WIFI_SUBNET="<wifi-subnet>"
fi
echo "=== Wi-Fi subnet (derived from wlan0 route) ==="
echo "WIFI_SUBNET=$WIFI_SUBNET"
echo

echo "=== Pivot commands (run on WORKSTATION, not on the stick) ==="
cat <<EOF
# SOCKS5 proxy via SSH to the stick
ssh -D 1080 user@172.16.0.1
curl --socks5-hostname 127.0.0.1:1080 http://TARGET/

# Scan a target subnet through the SOCKS proxy
proxychains4 nmap -sT -Pn $WIFI_SUBNET

# Local port forward: workstation http://127.0.0.1:8080 -> TARGET:80 via stick
ssh -L 8080:TARGET:80 user@172.16.0.1

# Remote port forward: stick 127.0.0.1:9000 -> workstation localhost:80
ssh -R 9000:localhost:80 user@172.16.0.1

# Transparent subnet route via sshuttle
sshuttle -r user@172.16.0.1 $WIFI_SUBNET

# Replace TARGET with the target host/IP; adjust ports as needed.
EOF
echo
echo "=== Extra tooling hints ==="
cat <<'EOF'
- chisel and ligolo-ng: use ARM64 release binaries on the stick, placed in
  /usr/local/bin (e.g. `install-toolkit.sh net` installs the network set).
- AWG tunnel (if configured): `awg-quick up <iface>` (e.g. awg0) on the stick.
- NOTE: ssh, sshuttle, proxychains4 and curl run on the workstation; the
  stick has no ssh client and this script only reads local routing state.
EOF

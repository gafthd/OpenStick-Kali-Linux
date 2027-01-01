#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi
REAL_USER="${SUDO_USER:-$USER}"

IPTABLES="$(command -v iptables || true)"
if [ -z "$IPTABLES" ]; then
    if [ -x /sbin/iptables ]; then
        IPTABLES=/sbin/iptables
    else
        echo "error: iptables not found" >&2
        exit 1
    fi
fi

COMMENT="stick-isolate"

usage() {
    cat <<EOF
Usage:
  $(basename "$0") on
  $(basename "$0") off
  $(basename "$0") status
  $(basename "$0") --help

Toggle forwarding isolation for the malware/test lab.

  on      Insert idempotent FORWARD DROP rules (comment '$COMMENT') for
          traffic entering or leaving br0.
  off     Delete all matching '$COMMENT' rules.
  status  Show net.ipv4.ip_forward and matching rules.

What still works while isolated:
  - DHCP and DNS to 172.16.0.1 (they are INPUT/OUTPUT, not FORWARD).
  - USB SSH to the stick (INPUT).
What breaks:
  - Clients on br0 (USB/AP) lose all internet/uplink access.
Caveats:
  - Rules do NOT survive reboot or a NetworkManager restart/reload.
  - Use together with capture.sh (and fake-inet.sh for a fake Internet).
EOF
}

rule_exists() {
    local dir="$1"
    if [ "$dir" = "in" ]; then
        "$IPTABLES" -w -C FORWARD -m comment --comment "$COMMENT" -i br0 -j DROP 2>/dev/null
    else
        "$IPTABLES" -w -C FORWARD -m comment --comment "$COMMENT" -o br0 -j DROP 2>/dev/null
    fi
}

rule_insert() {
    local dir="$1"
    if [ "$dir" = "in" ]; then
        "$IPTABLES" -w -I FORWARD 1 -m comment --comment "$COMMENT" -i br0 -j DROP
    else
        "$IPTABLES" -w -I FORWARD 1 -m comment --comment "$COMMENT" -o br0 -j DROP
    fi
}

rule_delete() {
    local dir="$1"
    if [ "$dir" = "in" ]; then
        "$IPTABLES" -w -D FORWARD -m comment --comment "$COMMENT" -i br0 -j DROP
    else
        "$IPTABLES" -w -D FORWARD -m comment --comment "$COMMENT" -o br0 -j DROP
    fi
}

print_status() {
    local fwd rules active
    fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)"
    rules="$("$IPTABLES" -w -S FORWARD 2>/dev/null | grep -F -- "$COMMENT" || true)"
    if [ -n "$rules" ]; then
        active="ACTIVE"
    else
        active="INACTIVE"
    fi
    echo "Forwarding isolation: $active"
    echo "net.ipv4.ip_forward:  $fwd"
    echo "Matching FORWARD rules (comment '$COMMENT'):"
    if [ -n "$rules" ]; then
        printf '%s\n' "$rules" | sed 's/^/  /'
    else
        echo "  (none)"
    fi
}

cmd_on() {
    echo "WARNING: Enabling forwarding isolation will cut Internet/uplink access"
    echo "         for all clients on br0 (USB/AP) while it is active."
    local dir
    for dir in in out; do
        if rule_exists "$dir"; then
            echo "Rule already present ($dir)."
        else
            rule_insert "$dir"
            echo "Inserted FORWARD DROP rule ($dir)."
        fi
    done
    echo
    print_status
    echo
    echo "Still working: DHCP/DNS to 172.16.0.1 (INPUT/OUTPUT) and USB SSH (INPUT)."
    echo "Reminder: rules do NOT survive reboot or a NetworkManager restart."
    echo "Pair with: capture.sh start   (and fake-inet.sh start for a fake Internet)"
}

cmd_off() {
    local dir removed=0
    for dir in in out; do
        while rule_exists "$dir"; do
            rule_delete "$dir"
            removed=$((removed + 1))
        done
    done
    if [ "$removed" -gt 0 ]; then
        echo "Removed $removed isolation rule(s)."
    else
        echo "No isolation rules to remove."
    fi
    echo
    print_status
    echo
    echo "Reminder: rules do NOT survive reboot or a NetworkManager restart."
}

cmd_status() {
    print_status
    echo
    echo "Note: these rules do NOT survive reboot or a NetworkManager restart."
    echo "Isolated clients still reach DHCP/DNS on 172.16.0.1 and USB SSH works."
}

if [ "$#" -ne 1 ]; then
    usage
    exit 2
fi

case "$1" in
    on)
        cmd_on ;;
    off)
        cmd_off ;;
    status)
        cmd_status ;;
    -h|--help|help)
        usage ;;
    *)
        echo "error: unknown argument: $1" >&2
        usage >&2
        exit 2 ;;
esac

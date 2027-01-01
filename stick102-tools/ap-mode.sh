#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# ap-mode.sh - quick wrapper around net-ctl.sh for AP / AP+STA hotspot modes.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
NET_CTL="/usr/local/bin/net-ctl.sh"
HOSTAPD_LOG="/run/net-ctl/hostapd.log"

usage() {
    cat <<'EOF'
ap-mode.sh - start/stop/inspect the Wi-Fi access point via net-ctl.sh

USAGE
  ap-mode.sh up [--ap+sta] <ssid> <password> [channel]
  ap-mode.sh off
  ap-mode.sh status
  ap-mode.sh log [lines]
  ap-mode.sh help

COMMANDS
  up [--ap+sta] <ssid> <password> [channel]
      Configure the AP SSID/password (and optional 2.4 GHz channel 1-13)
      with "net-ctl.sh set-ap", then start "net-ctl.sh wifi ap" (or
      "wifi ap+sta" with --ap+sta). The password must be at least 8
      characters. In --ap+sta mode, the AP shares the uplink station's
      channel (single radio), so the channel argument is only saved; the
      effective AP channel follows the STA link.
  off
      Run "net-ctl.sh wifi off". This blocks the radio; use
      "net-ctl.sh wifi sta" to return to station/uplink mode, or start
      the AP again with "ap-mode.sh up ...".
  status
      Show "net-ctl.sh status", the hostapd process, iw interfaces and
      the configured AP settings.
  log [lines]
      Show the last N lines (default 50) of /run/net-ctl/hostapd.log.
  help
      Show this help.

EXAMPLES
  ap-mode.sh up MyHotspot SecretPass123
  ap-mode.sh up MyHotspot SecretPass123 6
  ap-mode.sh up --ap+sta MyHotspot SecretPass123
  ap-mode.sh status
  ap-mode.sh log 100
  ap-mode.sh off

CAVEATS
  * The AP is bridged into br0 (172.16.0.1/24): USB and Wi-Fi clients
    share the 172.16.0.0/24 LAN and get DHCP from NetworkManager's
    shared br0 profile.
  * Starting/stopping reloads the wcn36xx driver via net-ctl and can
    take 20-40 seconds.
  * --ap+sta requires working STA credentials in /etc/net-ctl.conf
    (set with "net-ctl.sh set-sta <ssid> <pass>"); the AP channel
    follows the uplink STA and is 2.4 GHz only.
  * For authorized hotspot use only; do not impersonate networks you do
    not own or have written permission to test.

AUTHORIZATION
  Only run an access point or impersonate an SSID on networks and
  premises you own or are explicitly authorized to test.
EOF
}

die() {
    echo "ap-mode.sh: $*" >&2
    exit 1
}

if [ "$#" -eq 0 ]; then
    usage >&2
    exit 1
fi

case "$1" in
    -h|--help|help)
        usage
        exit 0
        ;;
esac

if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
    echo "Error: net-ctl.sh not found (expected /usr/local/bin/net-ctl.sh)." >&2
    exit 1
fi

read_conf_value() {
    local key="$1" line val
    line="$(sudo grep -m1 "^${key}=" /etc/net-ctl.conf 2>/dev/null || true)"
    [ -n "$line" ] || return 0
    val="${line#*=}"
    val="$(printf '%s\n' "$val" | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')"
    printf '%s' "$val"
}

iw_dev_summary() {
    local out
    out="$(iw dev 2>/dev/null || sudo iw dev 2>/dev/null || true)"
    if [ -z "$out" ]; then
        echo "iw dev returned no interfaces."
    else
        printf '%s\n' "$out"
    fi
}

cmd_up() {
    local mode="ap"
    local -a pos=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --ap+sta)
                mode="ap+sta"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --*)
                echo "ap-mode.sh: unknown option: $1" >&2
                exit 1
                ;;
            *)
                pos+=("$1")
                shift
                ;;
        esac
    done
    if [ "${#pos[@]}" -lt 2 ] || [ "${#pos[@]}" -gt 3 ]; then
        echo "ap-mode.sh: up requires <ssid> <password> [channel]" >&2
        echo "Try 'ap-mode.sh help' for usage." >&2
        exit 1
    fi
    local ssid="${pos[0]}" pass="${pos[1]}" ch="${pos[2]:-}"
    [ -n "$ssid" ] || die "SSID cannot be empty"
    local ssid_bytes
    ssid_bytes="$(printf '%s' "$ssid" | wc -c | tr -d ' ')"
    if [ "$ssid_bytes" -gt 32 ]; then
        die "SSID is ${ssid_bytes} bytes; 802.11 allows at most 32 bytes"
    fi
    if [ "${#pass}" -lt 8 ]; then
        die "password must be at least 8 characters (WPA-PSK minimum)"
    fi
    if [ "${#pass}" -gt 63 ]; then
        echo "Warning: password is longer than 63 characters; hostapd may reject it." >&2
    fi
    if [ -n "$ch" ]; then
        if ! [[ "$ch" =~ ^[0-9]+$ ]] || [ "$ch" -lt 1 ] || [ "$ch" -gt 13 ]; then
            die "channel must be an integer between 1 and 13 (2.4 GHz)"
        fi
    fi

    if [ "$mode" = "ap+sta" ]; then
        local sta_ssid sta_pass
        sta_ssid="$(read_conf_value STA_SSID || true)"
        sta_pass="$(read_conf_value STA_PASS || true)"
        if [ -z "$sta_ssid" ] || [ "$sta_ssid" = "Home-WiFi" ] || [ -z "$sta_pass" ] || [ "$sta_pass" = "HomePassword" ]; then
            echo "Warning: STA uplink credentials look blank or default (STA_SSID='${sta_ssid}')." >&2
            echo "         Configure them first with: sudo $NET_CTL set-sta <ssid> <pass>" >&2
        fi
        echo "Note: in --ap+sta mode the AP must share the uplink STA channel; the AP channel follows the STA link (2.4 GHz only)."
    fi

    echo "Configuring AP SSID '$ssid' ($mode)..."
    if [ -n "$ch" ]; then
        if ! "$NET_CTL" set-ap "$ssid" "$pass" "$ch"; then
            echo "Error: net-ctl.sh set-ap failed." >&2
            exit 1
        fi
    else
        if ! "$NET_CTL" set-ap "$ssid" "$pass"; then
            echo "Error: net-ctl.sh set-ap failed." >&2
            exit 1
        fi
    fi

    echo "Starting Wi-Fi mode '$mode'..."
    if ! "$NET_CTL" wifi "$mode"; then
        echo "Error: net-ctl.sh wifi $mode failed." >&2
        echo "Check the hostapd log with: ap-mode.sh log 100" >&2
        exit 1
    fi

    echo
    echo "=== net-ctl status ==="
    "$NET_CTL" status || true

    local configured_ch effective_ch ap_iface
    configured_ch="$ch"
    if [ -z "$configured_ch" ]; then
        configured_ch="$(read_conf_value WIFI_CHANNEL || true)"
    fi
    ap_iface="wlan0"
    effective_ch="$configured_ch"
    if [ "$mode" = "ap+sta" ]; then
        ap_iface="uap0"
        effective_ch="$(sudo iw dev uap0 info 2>/dev/null | awk '/channel/ { print $2; exit }' || true)"
        if [ -z "$effective_ch" ]; then
            effective_ch="$(sudo iw dev wlan0 info 2>/dev/null | awk '/channel/ { print $2; exit }' || true)"
        fi
    fi

    echo
    echo "=== Access point ==="
    echo "  Mode        : $mode"
    echo "  AP interface: $ap_iface (bridged into br0)"
    echo "  SSID        : $ssid"
    if [ -n "$ch" ]; then
        echo "  Channel     : ${effective_ch:-$ch} (requested: $ch)"
    else
        echo "  Channel     : ${effective_ch:-unknown}"
    fi
    echo "  Password    : $pass"
    echo "  Stick LAN IP: 172.16.0.1 (br0, 172.16.0.0/24)"
    echo "  DHCP hint   : clients receive addresses from the shared 172.16.0.0/24"
    echo "                br0 pool (gateway/DNS 172.16.0.1); USB and Wi-Fi"
    echo "                clients are bridged together in the same subnet."
    echo "  hostapd log : $HOSTAPD_LOG"
    if [ "$mode" = "ap+sta" ]; then
        echo "  Uplink STA  : $(read_conf_value STA_SSID || true) on wlan0 (AP channel follows STA)"
    fi
    echo "  Stop AP     : ap-mode.sh off  (or 'net-ctl.sh wifi sta' to return to uplink)"
}

cmd_off() {
    if [ "$#" -gt 0 ]; then
        die "off takes no arguments"
    fi
    if ! "$NET_CTL" wifi off; then
        echo "Error: net-ctl.sh wifi off failed." >&2
        exit 1
    fi
    echo "Wi-Fi/AP is now OFF (the radio is soft-blocked by net-ctl)."
    echo "Return to station/uplink with: $NET_CTL wifi sta"
    echo "Or start an AP again with: ap-mode.sh up <ssid> <password> [channel]"
}

cmd_status() {
    if [ "$#" -gt 0 ]; then
        die "status takes no arguments"
    fi
    echo "=== net-ctl status ==="
    "$NET_CTL" status || true
    echo
    echo "=== Configured AP ==="
    echo "  AP SSID    : $(read_conf_value WIFI_SSID || true)"
    echo "  AP channel : $(read_conf_value WIFI_CHANNEL || true)"
    echo "  STA SSID   : $(read_conf_value STA_SSID || true)"
    echo
    echo "=== hostapd process ==="
    local ps_out
    ps_out="$(ps -eo pid,user,args 2>/dev/null | grep '[h]ostapd' || true)"
    if [ -n "$ps_out" ]; then
        printf '%s\n' "$ps_out"
    else
        echo "hostapd is not running."
    fi
    echo
    echo "=== iw dev ==="
    iw_dev_summary
}

cmd_log() {
    local lines="50"
    if [ "$#" -gt 1 ]; then
        die "log takes at most one argument: log [lines]"
    fi
    if [ "$#" -eq 1 ]; then
        lines="$1"
    fi
    if ! [[ "$lines" =~ ^[1-9][0-9]*$ ]]; then
        die "lines must be a positive integer"
    fi
    if ! sudo test -f "$HOSTAPD_LOG"; then
        echo "No hostapd log yet at $HOSTAPD_LOG." >&2
        echo "Start the AP first, for example: ap-mode.sh up MyHotspot SecretPass123" >&2
        exit 1
    fi
    sudo tail -n "$lines" "$HOSTAPD_LOG"
}

SUBCMD="$1"
shift

case "$SUBCMD" in
    up)
        cmd_up "$@"
        ;;
    off)
        cmd_off "$@"
        ;;
    status)
        cmd_status "$@"
        ;;
    log)
        cmd_log "$@"
        ;;
    help|-h|--help)
        usage
        ;;
    *)
        echo "ap-mode.sh: unknown command: $SUBCMD" >&2
        usage >&2
        exit 1
        ;;
esac

#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# monitor-mode.sh - monitor mode lifecycle and passive capture on wlan0.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
STATE_FILE="$LOGS_DIR/monitor-state"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
NET_CTL="/usr/local/bin/net-ctl.sh"
if [ ! -x "$NET_CTL" ]; then
    NET_CTL="$(command -v net-ctl.sh 2>/dev/null || true)"
fi

usage() {
    cat <<'EOF'
monitor-mode.sh - put the Wi-Fi radio into monitor mode, capture, and restore

USAGE
  monitor-mode.sh start  [--iface wlan0]
  monitor-mode.sh stop   [--iface wlan0]
  monitor-mode.sh status [--iface wlan0]
  monitor-mode.sh capture <out.pcap> [--seconds N] [--iface wlan0]
  monitor-mode.sh --help

COMMANDS
  start      Save the current net-ctl Wi-Fi mode to logs/monitor-state,
             turn Wi-Fi off via net-ctl.sh, unblock rfkill, release the
             interface from NetworkManager, switch it to monitor mode
             and bring it up. Refuses to start if a state file already
             exists (run stop first).
  stop       Bring the interface down, switch it back to managed,
             re-enable NetworkManager, and restore the saved Wi-Fi
             mode with net-ctl.sh wifi <saved>. Falls back to WIFI_MODE
             in /etc/net-ctl.conf, then to 'sta'. Safe to run when
             monitor mode is already stopped.
  status     Show the current iw type, monitor state, and state file.
  capture    Capture to a pcap. If monitor mode is not active it is
             started automatically and stopped again afterwards (even
             on error or Ctrl-C). Without --seconds it runs until
             Ctrl-C. The pcap is chowned back to the invoking user.

OPTIONS
  --seconds N   Capture for N seconds (capture only; requires timeout)
  --iface IFACE Interface to use (default: wlan0)
  -h, --help    Show this help and exit

EXAMPLES
  monitor-mode.sh start
  monitor-mode.sh capture /home/user/tools/logs/capture.pcap --seconds 60
  monitor-mode.sh capture /home/user/tools/logs/capture.pcap
  monitor-mode.sh status
  monitor-mode.sh stop

CAVEATS
  * wcn36xx supports monitor mode passively: NO frame injection.
  * 2.4 GHz only (single radio).
  * Starting/stopping reloads the wcn36xx driver via net-ctl and may
    take 20-40 seconds; the Wi-Fi uplink is down in the meantime.
  * While capturing, the interface is unmanaged and the normal uplink
    / AP is unavailable; capture auto-restores the saved mode on exit.
  * pcap files can grow quickly; check disk space.

AUTHORIZATION
  Only capture traffic on networks you own or have explicit written
  permission to test. Intercepting communications without authorization
  may be illegal.
EOF
}

die() {
    echo "monitor-mode.sh: $*" >&2
    exit 1
}

for _arg in "$@"; do
    case "$_arg" in
        -h|--help)
            usage
            exit 0
            ;;
    esac
done

if [ "$#" -eq 0 ]; then
    usage >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi

need_cmd() {
    local cmd="$1" hint="$2"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: '$cmd' is required but not installed." >&2
        echo "Install with: $hint" >&2
        exit 1
    fi
}

need_cmd iw "sudo apt-get update && sudo apt-get install -y iw"
need_cmd ip "sudo apt-get update && sudo apt-get install -y iproute2"

ensure_logs() {
    mkdir -p "$LOGS_DIR"
    chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true
}

chown_user() {
    if [ -e "$1" ]; then
        chown "$REAL_USER": "$1" 2>/dev/null || true
    fi
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

read_conf_value() {
    local key="$1" line val
    [ -r /etc/net-ctl.conf ] || return 0
    line="$(grep -m1 "^${key}=" /etc/net-ctl.conf 2>/dev/null || true)"
    [ -n "$line" ] || return 0
    val="${line#*=}"
    val="$(printf '%s\n' "$val" | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')"
    printf '%s' "$val"
}

read_kv_file() {
    local file="$1" key="$2" line val
    [ -r "$file" ] || return 0
    line="$(grep -m1 "^${key}=" "$file" 2>/dev/null || true)"
    [ -n "$line" ] || return 0
    val="${line#*=}"
    case "$val" in
        \'*)
            val="${val#\'}"
            val="${val%\'}"
            ;;
        \"*)
            val="${val#\"}"
            val="${val%\"}"
            ;;
    esac
    printf '%s' "$val"
}

iface_type() {
    local iface="$1" out
    out="$(iw dev "$iface" info 2>/dev/null || true)"
    printf '%s\n' "$out" | awk '$1 == "type" { print $2; exit }'
}

unblock_wlan_rfkill() {
    local rf
    for rf in /sys/class/rfkill/rfkill*; do
        [ -f "$rf/type" ] || continue
        if [ "$(cat "$rf/type" 2>/dev/null || true)" = "wlan" ]; then
            printf '0\n' > "$rf/soft" 2>/dev/null || true
        fi
    done
}

wait_for_iface() {
    local iface="$1" tries="${2:-40}" i=0
    while [ "$i" -lt "$tries" ]; do
        [ -d "/sys/class/net/$iface" ] && return 0
        sleep 0.5
        i=$((i + 1))
    done
    return 1
}

prepare_managed_iface() {
    local iface="$1"
    if [ -d "/sys/class/net/$iface" ]; then
        ip link set "$iface" down 2>/dev/null || true
        iw dev "$iface" set type managed 2>/dev/null || true
    fi
    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set "$iface" managed yes >/dev/null 2>&1 || true
    fi
    unblock_wlan_rfkill
}

restore_radio() {
    local mode="$1" iface="$2"
    prepare_managed_iface "$iface"
    if [ -z "$mode" ]; then
        echo "Warning: no saved Wi-Fi mode available; not restoring a net-ctl mode." >&2
        return 0
    fi
    if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
        echo "Error: net-ctl.sh not found; cannot restore Wi-Fi mode '$mode'." >&2
        return 1
    fi
    echo "Restoring Wi-Fi mode '$mode'..."
    "$NET_CTL" wifi "$mode"
}

save_state() {
    local mode="$1" iface="$2"
    {
        printf "WIFI_MODE=%s\n" "$(sh_quote "$mode")"
        printf "IFACE=%s\n" "$(sh_quote "$iface")"
    } > "$STATE_FILE.tmp"
    chmod 600 "$STATE_FILE.tmp"
    mv -f "$STATE_FILE.tmp" "$STATE_FILE"
    chown_user "$STATE_FILE"
}

start_monitor() {
    local iface="$1" saved curtype nowtype
    if [ "$(id -u)" -ne 0 ]; then
        die "start must run as root"
    fi
    if [ ! -d "/sys/class/net/$iface" ]; then
        echo "Error: interface '$iface' not found." >&2
        return 1
    fi
    if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
        echo "Error: net-ctl.sh not found (expected /usr/local/bin/net-ctl.sh)." >&2
        return 1
    fi
    if [ -f "$STATE_FILE" ]; then
        curtype="$(iface_type "$iface" || true)"
        if [ "$curtype" = "monitor" ]; then
            echo "Error: monitor mode is already active on $iface (state file exists)." >&2
        else
            echo "Error: state file $STATE_FILE already exists (stale?)." >&2
        fi
        echo "Run 'monitor-mode.sh stop --iface $iface' first." >&2
        return 1
    fi
    curtype="$(iface_type "$iface" || true)"
    if [ "$curtype" = "monitor" ]; then
        echo "Error: $iface is already in monitor mode but no state file exists; refusing to guess the original mode." >&2
        return 1
    fi

    ensure_logs
    saved="$(read_conf_value WIFI_MODE || true)"
    if [ -n "$saved" ]; then
        echo "Saved current Wi-Fi mode '$saved' to $STATE_FILE."
    else
        echo "Warning: could not read WIFI_MODE from /etc/net-ctl.conf; it will not be restored automatically." >&2
    fi
    save_state "$saved" "$iface"

    echo "Turning Wi-Fi off via net-ctl..."
    if ! "$NET_CTL" wifi off; then
        echo "Error: '$NET_CTL wifi off' failed; restoring previous mode..." >&2
        if ! restore_radio "$saved" "$iface"; then
            echo "Warning: restoration also failed; restore manually with: sudo $NET_CTL wifi '${saved:-sta}'" >&2
        fi
        rm -f "$STATE_FILE"
        return 1
    fi

    unblock_wlan_rfkill
    if ! wait_for_iface "$iface" 40; then
        echo "Error: interface $iface did not appear after Wi-Fi off; restoring..." >&2
        if ! restore_radio "$saved" "$iface"; then
            echo "Warning: restoration failed; restore manually with: sudo $NET_CTL wifi '${saved:-sta}'" >&2
        fi
        rm -f "$STATE_FILE"
        return 1
    fi

    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set "$iface" managed no >/dev/null 2>&1 || true
    fi
    ip link set "$iface" down 2>/dev/null || true
    if ! iw dev "$iface" set type monitor; then
        echo "Error: could not switch $iface to monitor mode; restoring..." >&2
        if ! restore_radio "$saved" "$iface"; then
            echo "Warning: restoration failed; restore manually with: sudo $NET_CTL wifi '${saved:-sta}'" >&2
        fi
        rm -f "$STATE_FILE"
        return 1
    fi
    if ! ip link set "$iface" up; then
        echo "Error: could not bring $iface up in monitor mode; restoring..." >&2
        if ! restore_radio "$saved" "$iface"; then
            echo "Warning: restoration failed; restore manually with: sudo $NET_CTL wifi '${saved:-sta}'" >&2
        fi
        rm -f "$STATE_FILE"
        return 1
    fi
    nowtype="$(iface_type "$iface" || true)"
    if [ "$nowtype" != "monitor" ]; then
        echo "Error: verification failed: $iface type is '${nowtype:-unknown}', not monitor; restoring..." >&2
        if ! restore_radio "$saved" "$iface"; then
            echo "Warning: restoration failed; restore manually with: sudo $NET_CTL wifi '${saved:-sta}'" >&2
        fi
        rm -f "$STATE_FILE"
        return 1
    fi

    chown_user "$STATE_FILE"
    echo "Monitor mode is ACTIVE on $iface."
    echo "Saved Wi-Fi mode : ${saved:-<unknown>} (stored in $STATE_FILE)"
    echo "Radio            : passive only, no injection, 2.4 GHz"
    echo "Example capture  : sudo tcpdump -i $iface -s0 -U -w \"$LOGS_DIR/capture.pcap\""
    echo "Stop and restore : monitor-mode.sh stop --iface $iface"
    return 0
}

cmd_stop() {
    local state_exists=0 saved="" state_iface="" curtype rc=0
    if [ -f "$STATE_FILE" ]; then
        state_exists=1
        saved="$(read_kv_file "$STATE_FILE" WIFI_MODE || true)"
        state_iface="$(read_kv_file "$STATE_FILE" IFACE || true)"
    fi
    if [ "$IFACE_SET" -eq 0 ] && [ -n "$state_iface" ]; then
        IFACE="$state_iface"
    fi
    curtype="$(iface_type "$IFACE" || true)"

    if [ "$state_exists" -eq 0 ] && [ "$curtype" != "monitor" ]; then
        echo "Monitor mode is not active on $IFACE (no state file); nothing to stop."
        echo "Current iw type: ${curtype:-unknown}"
        return 0
    fi

    if [ -z "$saved" ]; then
        saved="$(read_conf_value WIFI_MODE || true)"
        if [ -n "$saved" ]; then
            echo "State file had no saved mode; using WIFI_MODE='$saved' from /etc/net-ctl.conf."
        fi
    fi
    if [ -z "$saved" ]; then
        saved="sta"
        echo "No saved mode found; defaulting to 'sta'."
    fi

    if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
        echo "Error: net-ctl.sh not found; cannot restore Wi-Fi mode '$saved'." >&2
        return 1
    fi

    echo "Leaving monitor mode on $IFACE and restoring Wi-Fi mode '$saved'..."
    prepare_managed_iface "$IFACE"
    if "$NET_CTL" wifi "$saved"; then
        echo "Monitor mode stopped; Wi-Fi restored to '$saved'."
    else
        rc=1
        echo "Warning: failed to restore Wi-Fi mode '$saved'." >&2
        echo "Try manually: sudo $NET_CTL wifi '$saved'" >&2
    fi
    rm -f "$STATE_FILE"
    return "$rc"
}

cmd_status() {
    local curtype state_iface=""
    if [ "$IFACE_SET" -eq 0 ] && [ -f "$STATE_FILE" ]; then
        state_iface="$(read_kv_file "$STATE_FILE" IFACE || true)"
        if [ -n "$state_iface" ]; then
            IFACE="$state_iface"
        fi
    fi
    curtype="$(iface_type "$IFACE" || true)"

    echo "=== monitor-mode status ==="
    echo "Interface  : $IFACE"
    if [ -d "/sys/class/net/$IFACE" ]; then
        echo "iw type    : ${curtype:-unknown}"
        iw dev "$IFACE" info 2>/dev/null | awk '$1 == "Interface" || $1 == "addr" || $1 == "ssid" || $1 == "type" || $1 == "channel" { print "  " $0 }' || true
    else
        echo "iw type    : <interface not present>"
    fi
    if [ "$curtype" = "monitor" ]; then
        echo "Monitor    : ACTIVE"
    else
        echo "Monitor    : inactive"
    fi
    if [ -f "$STATE_FILE" ]; then
        echo "State file : $STATE_FILE"
        sed 's/^/  /' "$STATE_FILE" 2>/dev/null || true
        if [ "$curtype" != "monitor" ]; then
            echo "Note       : state file exists but $IFACE is not in monitor mode (stale state; run 'monitor-mode.sh stop')."
        fi
    else
        echo "State file : (none)"
    fi
    return 0
}

cmd_capture() {
    local out="$1" seconds="$2" cap_rc=0 stop_failed=0
    need_cmd tcpdump "sudo apt-get update && sudo apt-get install -y tcpdump"
    if [ -n "$seconds" ]; then
        need_cmd timeout "sudo apt-get update && sudo apt-get install -y coreutils"
    fi
    if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
        echo "Error: net-ctl.sh not found (expected /usr/local/bin/net-ctl.sh)." >&2
        exit 1
    fi

    mkdir -p "$(dirname "$out")" 2>/dev/null || true
    if [ ! -d "$(dirname "$out")" ]; then
        echo "Error: output directory does not exist: $(dirname "$out")" >&2
        exit 1
    fi

    if [ "$(iface_type "$IFACE" || true)" != "monitor" ]; then
        echo "Interface $IFACE is not in monitor mode; starting monitor mode..."
        if ! start_monitor "$IFACE"; then
            echo "Error: could not start monitor mode." >&2
            exit 1
        fi
        AUTO=1
    fi

    TCPDUMP_PID=""
    trap cleanup_capture EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    echo "Capturing on $IFACE to $out ..."
    if [ -n "$seconds" ]; then
        echo "Stopping after ${seconds}s (Ctrl-C stops early)."
        sudo timeout --signal=INT "$seconds" tcpdump -i "$IFACE" -s0 -U -w "$out" &
    else
        echo "Press Ctrl-C to stop."
        sudo tcpdump -i "$IFACE" -s0 -U -w "$out" &
    fi
    TCPDUMP_PID=$!
    set +e
    wait "$TCPDUMP_PID"
    cap_rc=$?
    set -e
    TCPDUMP_PID=""

    case "$cap_rc" in
        0|124|130|143) ;;
        *)
            echo "Error: tcpdump exited with status $cap_rc." >&2
            exit "$cap_rc"
            ;;
    esac

    if [ "$AUTO" -eq 1 ]; then
        echo "Stopping monitor mode and restoring saved Wi-Fi mode..."
        if ! "$SCRIPT_PATH" stop --iface "$IFACE"; then
            echo "Warning: failed to restore Wi-Fi; run: monitor-mode.sh stop --iface $IFACE" >&2
            stop_failed=1
        fi
        AUTO=0
    fi

    if [ ! -f "$out" ]; then
        echo "Error: capture file was not created: $out" >&2
        exit 1
    fi
    chown_user "$out"
    local size_bytes size_human
    size_bytes="$(stat -c '%s' "$out" 2>/dev/null || wc -c < "$out")"
    size_human="$(du -h "$out" 2>/dev/null | awk '{print $1}' || true)"
    echo "Capture saved: $out (${size_bytes} bytes${size_human:+, $size_human})"
    echo "Inspect with: sudo tshark -r \"$out\""
    if [ "$stop_failed" -eq 1 ]; then
        exit 1
    fi
    return 0
}

cleanup_capture() {
    local rc=$? i=0
    trap - EXIT INT TERM
    if [ -n "${TCPDUMP_PID:-}" ] && kill -0 "$TCPDUMP_PID" 2>/dev/null; then
        kill -INT "$TCPDUMP_PID" 2>/dev/null || true
        while [ "$i" -lt 25 ] && kill -0 "$TCPDUMP_PID" 2>/dev/null; do
            sleep 0.2
            i=$((i + 1))
        done
        if kill -0 "$TCPDUMP_PID" 2>/dev/null; then
            kill -TERM "$TCPDUMP_PID" 2>/dev/null || true
        fi
        wait "$TCPDUMP_PID" 2>/dev/null || true
    fi
    if [ "${AUTO:-0}" -eq 1 ]; then
        trap '' INT TERM
        echo "Stopping monitor mode and restoring saved Wi-Fi mode..." >&2
        "$SCRIPT_PATH" stop --iface "${IFACE:-wlan0}" || echo "Warning: failed to restore Wi-Fi; run: monitor-mode.sh stop --iface ${IFACE:-wlan0}" >&2
    fi
    if [ -n "${OUT:-}" ] && [ -f "$OUT" ]; then
        chown_user "$OUT"
    fi
    exit "$rc"
}

IFACE="wlan0"
IFACE_SET=0
OUT=""
SECONDS_ARG=""
AUTO=0
CMD="$1"
shift

case "$CMD" in
    start|stop|status)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --iface)
                    [ "$#" -ge 2 ] || die "--iface requires an interface name"
                    IFACE="$2"
                    IFACE_SET=1
                    shift 2
                    ;;
                --iface=*)
                    IFACE="${1#*=}"
                    IFACE_SET=1
                    shift
                    ;;
                -h|--help)
                    usage
                    exit 0
                    ;;
                *)
                    echo "monitor-mode.sh: unknown argument: $1" >&2
                    exit 1
                    ;;
            esac
        done
        [ -n "$IFACE" ] || die "--iface cannot be empty"
        ;;
    capture)
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --seconds)
                    [ "$#" -ge 2 ] || die "--seconds requires a number"
                    SECONDS_ARG="$2"
                    shift 2
                    ;;
                --seconds=*)
                    SECONDS_ARG="${1#*=}"
                    shift
                    ;;
                --iface)
                    [ "$#" -ge 2 ] || die "--iface requires an interface name"
                    IFACE="$2"
                    IFACE_SET=1
                    shift 2
                    ;;
                --iface=*)
                    IFACE="${1#*=}"
                    IFACE_SET=1
                    shift
                    ;;
                -h|--help)
                    usage
                    exit 0
                    ;;
                --*)
                    echo "monitor-mode.sh: unknown option: $1" >&2
                    exit 1
                    ;;
                *)
                    if [ -n "$OUT" ]; then
                        echo "monitor-mode.sh: unexpected extra argument: $1" >&2
                        exit 1
                    fi
                    OUT="$1"
                    shift
                    ;;
            esac
        done
        [ -n "$OUT" ] || die "capture requires an output file: monitor-mode.sh capture <out.pcap>"
        if [ -n "$SECONDS_ARG" ]; then
            if ! [[ "$SECONDS_ARG" =~ ^[1-9][0-9]*$ ]]; then
                die "--seconds must be a positive integer"
            fi
        fi
        case "$OUT" in
            /*) ;;
            *) OUT="$PWD/$OUT" ;;
        esac
        ;;
    *)
        echo "monitor-mode.sh: unknown command: $CMD" >&2
        usage >&2
        exit 1
        ;;
esac

case "$CMD" in
    start)
        start_monitor "$IFACE"
        ;;
    stop)
        cmd_stop
        ;;
    status)
        cmd_status
        ;;
    capture)
        cmd_capture "$OUT" "$SECONDS_ARG"
        ;;
esac

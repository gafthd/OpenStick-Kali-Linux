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

DEFAULT_IFACE="br0"

resolve_responder_logdir() {
    local settings=""
    local cand
    for cand in /usr/share/responder/settings.py /opt/responder/settings.py /usr/local/share/responder/settings.py; do
        if [ -f "$cand" ]; then
            settings="$cand"
            break
        fi
    done
    if [ -n "$settings" ]; then
        local base logsub
        base="$(dirname "$settings")"
        logsub="$(grep -E 'self\.LogDir[[:space:]]*=' "$settings" 2>/dev/null \
            | grep -oE "['\"][^'\"]+['\"]" | tail -n 1 | tr -d "\"'" || true)"
        if [ -n "$logsub" ]; then
            case "$logsub" in
                /*) echo "$logsub"; return 0 ;;
                *)  echo "$base/$logsub"; return 0 ;;
            esac
        fi
        echo "$base/logs"
        return 0
    fi
    echo "/usr/share/responder/logs"
}

list_up_interfaces() {
    ip -br link show up 2>/dev/null | awk '$1 != "lo" {print $1}' | tr '\n' ' ' | sed 's/[[:space:]]*$//; s/ /, /g' || true
}

usage() {
    local up
    up="$(list_up_interfaces)"
    cat <<EOF
Usage:
  $(basename "$0") [--iface IF] [--analyze] [--wpad] [--extra "args"]
  $(basename "$0") --help

Responder wrapper (LLMNR/NBT-NS/mDNS poisoner + rogue auth servers).

Options:
  --iface IF     Interface to attach to (default: $DEFAULT_IFACE)
  --analyze      Passive analyze mode (-A); see requests without poisoning
  --wpad         Start WPAD rogue proxy server (-w)
  --extra ARGS   Extra arguments passed to responder (split on whitespace)
  --help         Show this help

Available UP interfaces: ${up:-none detected}
Responder log directory: $(resolve_responder_logdir)

AUTHORIZATION WARNING:
  Run Responder ONLY on networks you own or have explicit written permission
  to test. It poisons name resolution on the attached LAN segment; on the
  wcn36xx AP / USB bridge this affects every client on that segment.
EOF
}

IFACE="$DEFAULT_IFACE"
ANALYZE=0
WPAD=0
EXTRA=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --iface)
            [ "$#" -ge 2 ] || { echo "error: --iface requires an argument" >&2; exit 2; }
            IFACE="$2"; shift 2 ;;
        --analyze)
            ANALYZE=1; shift ;;
        --wpad)
            WPAD=1; shift ;;
        --extra)
            [ "$#" -ge 2 ] || { echo "error: --extra requires an argument" >&2; exit 2; }
            EXTRA="$2"; shift 2 ;;
        -h|--help|help)
            usage; exit 0 ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage >&2
            exit 2 ;;
    esac
done

RESPONDER_BIN="$(command -v responder || true)"
if [ -z "$RESPONDER_BIN" ]; then
    for cand in /usr/sbin/responder /sbin/responder /usr/share/responder/Responder.py; do
        if [ -x "$cand" ]; then RESPONDER_BIN="$cand"; break; fi
    done
fi
if [ -z "$RESPONDER_BIN" ]; then
    echo "error: responder not found (expected /usr/sbin/responder)" >&2
    exit 1
fi

if ! ip link show dev "$IFACE" >/dev/null 2>&1; then
    echo "error: interface '$IFACE' does not exist." >&2
    echo "Available UP interfaces: $(list_up_interfaces)" >&2
    ip -br link >&2 || true
    exit 1
fi

RESP_LOGDIR="$(resolve_responder_logdir)"
mkdir -p "$RESP_LOGDIR"
chown "$REAL_USER": "$RESP_LOGDIR" 2>/dev/null || true

ARGS=(-I "$IFACE" -v)
if [ "$ANALYZE" -eq 1 ]; then
    ARGS+=(-A)
fi
if [ "$WPAD" -eq 1 ]; then
    ARGS+=(-w)
fi
if [ -n "$EXTRA" ]; then
    extra_arr=()
    read -r -a extra_arr <<< "$EXTRA"
    ARGS+=("${extra_arr[@]}")
fi

echo "================================================================"
echo " AUTHORIZED USE ONLY: test only networks you own or are permitted"
echo " to assess. Responder poisons the LAN segment attached to $IFACE"
echo " (wcn36xx AP / USB bridge clients will see poisoned answers)."
echo "================================================================"
if [ "$ANALYZE" -eq 1 ]; then
    echo "Mode:        analyze (passive, -A)"
else
    echo "Mode:        active poisoning"
fi
echo "Interface:   $IFACE"
echo "Command:     $RESPONDER_BIN ${ARGS[*]}"
echo "Log dir:     $RESP_LOGDIR"
echo "Session log: $RESP_LOGDIR/Responder-Session.log"
echo "Tail logs:   tail -f '$RESP_LOGDIR/Responder-Session.log'"
echo "Ctrl-C to stop."
echo

trap ':' INT
set +e
"$RESPONDER_BIN" "${ARGS[@]}"
rc=$?
set -e
trap - INT

echo
echo "Responder exited (status $rc)."
if [ -d "$RESP_LOGDIR" ]; then
    echo "Recent files in $RESP_LOGDIR:"
    recent="$(find "$RESP_LOGDIR" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 10 | cut -d' ' -f2- || true)"
    if [ -n "$recent" ]; then
        printf '%s\n' "$recent" | sed 's/^/  /'
    else
        echo "  (none yet)"
    fi
    echo "Tail logs: tail -f '$RESP_LOGDIR/Responder-Session.log'"
fi
if [ "$rc" -eq 130 ] || [ "$rc" -eq 0 ]; then
    exit 0
fi
exit "$rc"

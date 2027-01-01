#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
PY_SCRIPT="$TOOLS_DIR/fake-inet.py"
PID_FILE="$LOG_DIR/fake-inet.pid"
STATE_FILE="$LOG_DIR/fake-inet.state"
DEFAULT_LOG="$LOG_DIR/fake-inet.log"
STDERR_LOG="$LOG_DIR/fake-inet-stderr.log"

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi
REAL_USER="${SUDO_USER:-$USER}"

IPTABLES="$(command -v iptables || true)"
if [ -z "$IPTABLES" ] && [ -x /sbin/iptables ]; then
    IPTABLES=/sbin/iptables
fi

COMMENT="stick-fakeinet"

usage() {
    cat <<EOF
Usage:
  $(basename "$0") start [--iface br0] [--answer-ip 172.16.0.1] [--http-dir DIR] [--log FILE]
  $(basename "$0") stop
  $(basename "$0") status
  $(basename "$0") --help

Lightweight fake Internet (DNS + HTTP sinkhole) for malware detonation labs.

Commands:
  start    Start fake-inet.py in the background and install iptables nat
           PREROUTING REDIRECT rules (comment '$COMMENT'):
             IF udp/53 -> 127.0.0.1:1053, IF tcp/53 -> :1053, IF tcp/80 -> :8080
  stop     Stop fake-inet.py and remove all '$COMMENT' nat rules.
  status   Show PID/state, rules, log path, and last 10 log lines.

Defaults:
  iface br0, answer-ip 172.16.0.1, log $DEFAULT_LOG
  PID file: $PID_FILE

Pairing hint:
  Run 'isolate-gateway.sh on' alongside so clients cannot reach the real
  Internet. REDIRECT happens in nat PREROUTING, so local delivery works even
  with FORWARD DROP, and NetworkManager's dnsmasq on 172.16.0.1:53 is
  bypassed by the DNS redirect.
EOF
}

ensure_log_dir() {
    mkdir -p "$LOG_DIR"
    chown "$REAL_USER": "$LOG_DIR" 2>/dev/null || true
}

pid_is_fakeinet() {
    local pid="${1:-}"
    [ -n "$pid" ] || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/$pid/cmdline" ]; then
        tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'fake-inet.py' || return 1
    fi
    return 0
}

read_pid() {
    local pid=""
    if [ -f "$PID_FILE" ]; then
        pid="$(tr -dc '0-9' < "$PID_FILE" 2>/dev/null || true)"
    fi
    echo "$pid"
}

load_state() {
    STATE_IFACE=""
    STATE_ANSWER_IP=""
    STATE_HTTP_DIR=""
    STATE_LOG=""
    if [ -f "$STATE_FILE" ]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                IFACE) STATE_IFACE="$v" ;;
                ANSWER_IP) STATE_ANSWER_IP="$v" ;;
                HTTP_DIR) STATE_HTTP_DIR="$v" ;;
                LOG) STATE_LOG="$v" ;;
            esac
        done < "$STATE_FILE"
    fi
}

remove_rules() {
    [ -n "$IPTABLES" ] || return 0
    local rule spec parts
    local guard=0
    while [ "$guard" -lt 100 ]; do
        guard=$((guard + 1))
        rule="$("$IPTABLES" -w -t nat -S PREROUTING 2>/dev/null | grep -F -- "$COMMENT" | head -n 1 || true)"
        [ -n "$rule" ] || break
        spec="${rule#-A }"
        parts=()
        read -r -a parts <<< "$spec"
        if [ "${#parts[@]}" -lt 2 ]; then break; fi
        if ! "$IPTABLES" -w -t nat -D "${parts[@]}" 2>/dev/null; then
            break
        fi
    done
}

kill_existing() {
    local pid
    pid="$(read_pid)"
    if [ -n "$pid" ] && pid_is_fakeinet "$pid"; then
        kill -TERM "$pid" 2>/dev/null || true
        local i
        for i in $(seq 1 25); do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            sleep 0.2
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
            sleep 0.2
        fi
        echo "Stopped fake-inet (pid $pid)."
    fi
    rm -f "$PID_FILE" "$STATE_FILE"
}

write_state() {
    local iface="$1" answer_ip="$2" http_dir="$3" log_file="$4"
    {
        printf 'IFACE=%s\n' "$iface"
        printf 'ANSWER_IP=%s\n' "$answer_ip"
        printf 'HTTP_DIR=%s\n' "$http_dir"
        printf 'LOG=%s\n' "$log_file"
    } > "$STATE_FILE"
    chown "$REAL_USER": "$STATE_FILE" 2>/dev/null || true
}

add_redirect() {
    local proto="$1" dport="$2" toport="$3" iface="$4"
    if "$IPTABLES" -w -t nat -C PREROUTING -i "$iface" -p "$proto" --dport "$dport" \
        -m comment --comment "$COMMENT" -j REDIRECT --to-ports "$toport" 2>/dev/null; then
        return 0
    fi
    "$IPTABLES" -w -t nat -I PREROUTING 1 -i "$iface" -p "$proto" --dport "$dport" \
        -m comment --comment "$COMMENT" -j REDIRECT --to-ports "$toport"
}

tcp_dns_works() {
    python3 - <<'PY' >/dev/null 2>&1
import socket, struct, sys
q = (b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
     b"\x04test\x05local\x00" + struct.pack(">HH", 1, 1))
try:
    s = socket.create_connection(("127.0.0.1", 1053), timeout=1.5)
    s.settimeout(1.5)
    s.sendall(struct.pack(">H", len(q)) + q)
    hdr = s.recv(2)
    if len(hdr) != 2:
        sys.exit(1)
    n = struct.unpack(">H", hdr)[0]
    data = b""
    while len(data) < n:
        chunk = s.recv(n - len(data))
        if not chunk:
            break
        data += chunk
    s.close()
    sys.exit(0 if len(data) == n and n >= 12 else 1)
except Exception:
    sys.exit(1)
PY
}

remove_tcp_dns_rules() {
    [ -n "$IPTABLES" ] || return 0
    local rule spec parts guard=0
    while [ "$guard" -lt 50 ]; do
        guard=$((guard + 1))
        rule="$("$IPTABLES" -w -t nat -S PREROUTING 2>/dev/null \
            | grep -F -- "$COMMENT" | grep -E -- '-p tcp .*--dport 53 ' | head -n 1 || true)"
        [ -n "$rule" ] || break
        spec="${rule#-A }"
        parts=()
        read -r -a parts <<< "$spec"
        [ "${#parts[@]}" -ge 2 ] || break
        "$IPTABLES" -w -t nat -D "${parts[@]}" 2>/dev/null || break
    done
}

show_rules() {
    if [ -z "$IPTABLES" ]; then
        echo "  (iptables not found)"
        return 0
    fi
    local rules
    rules="$("$IPTABLES" -w -t nat -S PREROUTING 2>/dev/null | grep -F -- "$COMMENT" || true)"
    if [ -n "$rules" ]; then
        printf '%s\n' "$rules" | sed 's/^/  /'
    else
        echo "  (none)"
    fi
}

print_pairing_hint() {
    echo "Pairing hint: run 'isolate-gateway.sh on' alongside so clients cannot"
    echo "reach the real Internet. REDIRECT happens in nat PREROUTING (local"
    echo "delivery works even with FORWARD DROP), and it bypasses NM dnsmasq on 172.16.0.1:53."
}

cmd_start() {
    local iface="br0"
    local answer_ip="172.16.0.1"
    local http_dir=""
    local log_file="$DEFAULT_LOG"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iface)
                [ "$#" -ge 2 ] || { echo "error: --iface requires an argument" >&2; exit 2; }
                iface="$2"; shift 2 ;;
            --answer-ip)
                [ "$#" -ge 2 ] || { echo "error: --answer-ip requires an argument" >&2; exit 2; }
                answer_ip="$2"; shift 2 ;;
            --http-dir)
                [ "$#" -ge 2 ] || { echo "error: --http-dir requires an argument" >&2; exit 2; }
                http_dir="$2"; shift 2 ;;
            --log)
                [ "$#" -ge 2 ] || { echo "error: --log requires an argument" >&2; exit 2; }
                log_file="$2"; shift 2 ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                echo "error: unknown start argument: $1" >&2
                usage >&2
                exit 2 ;;
        esac
    done

    if [ ! -f "$PY_SCRIPT" ]; then
        echo "error: $PY_SCRIPT not found" >&2
        exit 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "error: python3 not found" >&2
        exit 1
    fi
    if [ -z "$IPTABLES" ]; then
        echo "error: iptables not found" >&2
        exit 1
    fi
    if ! ip link show dev "$iface" >/dev/null 2>&1; then
        echo "error: interface '$iface' does not exist" >&2
        ip -br link >&2 || true
        exit 1
    fi
    if ! [[ "$answer_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "error: invalid --answer-ip '$answer_ip'" >&2
        exit 2
    fi

    ensure_log_dir

    # Stop any existing instance (and its rules) first.
    kill_existing
    remove_rules

    local log_parent
    log_parent="$(dirname "$log_file")"
    mkdir -p "$log_parent"
    case "$log_parent" in
        "$LOG_DIR"|"$LOG_DIR"/*) chown "$REAL_USER": "$log_parent" 2>/dev/null || true ;;
    esac
    touch "$log_file" "$STDERR_LOG"
    chown "$REAL_USER": "$log_file" 2>/dev/null || true
    chown "$REAL_USER": "$STDERR_LOG" 2>/dev/null || true
    : > "$STDERR_LOG"
    chown "$REAL_USER": "$STDERR_LOG" 2>/dev/null || true

    local py_args=(--dns-port 1053 --http-port 8080 --answer-ip "$answer_ip" --log "$log_file")
    if [ -n "$http_dir" ]; then
        py_args+=(--http-dir "$http_dir")
    fi

    nohup python3 "$PY_SCRIPT" "${py_args[@]}" >"$STDERR_LOG" 2>&1 </dev/null &
    local pid=$!
    disown "$pid" 2>/dev/null || true
    echo "$pid" > "$PID_FILE"
    chown "$REAL_USER": "$PID_FILE" 2>/dev/null || true
    write_state "$iface" "$answer_ip" "$http_dir" "$log_file"

    sleep 0.7
    if ! pid_is_fakeinet "$pid"; then
        echo "error: fake-inet.py failed to stay running" >&2
        if [ -s "$STDERR_LOG" ]; then
            tail -n 20 "$STDERR_LOG" >&2 || true
        fi
        rm -f "$PID_FILE" "$STATE_FILE"
        remove_rules
        exit 1
    fi

    local failed=0
    add_redirect udp 53 1053 "$iface" || failed=1
    if tcp_dns_works; then
        add_redirect tcp 53 1053 "$iface" || failed=1
    else
        echo "warning: TCP DNS self-test failed; using UDP DNS only (no tcp/53 redirect)" >&2
        remove_tcp_dns_rules
    fi
    add_redirect tcp 80 8080 "$iface" || failed=1

    if [ "$failed" -ne 0 ]; then
        echo "error: failed to install iptables redirect rules; cleaning up" >&2
        kill_existing
        remove_rules
        exit 1
    fi

    echo "fake-inet started (pid $pid)."
    echo "Interface:  $iface"
    echo "Answer IP:  $answer_ip (A records, TTL 60)"
    echo "HTTP:       0.0.0.0:8080 (${http_dir:-built-in page})"
    echo "Log:        $log_file"
    echo "Stderr log: $STDERR_LOG"
    echo "Tail:       tail -f '$log_file'"
    echo "Rules:"
    show_rules
    echo
    print_pairing_hint
    echo "Stop: $(basename "$0") stop"
}

cmd_stop() {
    ensure_log_dir
    kill_existing
    if [ -n "$IPTABLES" ]; then
        remove_rules
    fi
    echo "fake-inet stopped; '$COMMENT' rules removed."
    if [ -n "$IPTABLES" ]; then
        echo "Remaining nat PREROUTING rules with '$COMMENT':"
        show_rules
    fi
}

cmd_status() {
    ensure_log_dir
    load_state
    local pid running="no"
    pid="$(read_pid)"
    if [ -n "$pid" ] && pid_is_fakeinet "$pid"; then
        running="yes"
    fi
    local log_file="${STATE_LOG:-$DEFAULT_LOG}"
    echo "fake-inet status: $running"
    if [ "$running" = "yes" ]; then
        echo "PID:        $pid"
    else
        echo "PID:        (not running${pid:+, stale pid file $pid})"
    fi
    echo "Interface:  ${STATE_IFACE:-(unknown)}"
    echo "Answer IP:  ${STATE_ANSWER_IP:-(unknown)}"
    echo "HTTP dir:   ${STATE_HTTP_DIR:-(built-in page)}"
    echo "Log:        $log_file"
    echo "Log tail (last 10 lines):"
    if [ -f "$log_file" ]; then
        tail -n 10 "$log_file" | sed 's/^/  /'
    else
        echo "  (no log file yet)"
    fi
    echo "nat PREROUTING rules (comment '$COMMENT'):"
    show_rules
    echo
    print_pairing_hint
}

if [ "$#" -lt 1 ]; then
    usage
    exit 2
fi

case "$1" in
    start)
        shift
        cmd_start "$@" ;;
    stop)
        shift
        [ "$#" -eq 0 ] || { echo "error: stop takes no arguments" >&2; exit 2; }
        cmd_stop ;;
    status)
        shift
        [ "$#" -eq 0 ] || { echo "error: status takes no arguments" >&2; exit 2; }
        cmd_status ;;
    -h|--help|help)
        usage ;;
    *)
        echo "error: unknown command: $1" >&2
        usage >&2
        exit 2 ;;
esac

#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
CAP_DIR="$LOG_DIR/captures"
STATE_FILE="$LOG_DIR/capture.state"
CAP_LOG="$LOG_DIR/capture-tcpdump.log"

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi
REAL_USER="${SUDO_USER:-$USER}"

usage() {
    cat <<EOF
Usage:
  $(basename "$0") start [--iface IF] [--out FILE] [--filter "BPF"]
  $(basename "$0") stop
  $(basename "$0") status
  $(basename "$0") summary [FILE]
  $(basename "$0") live [iface] [filter]
  $(basename "$0") --help

Packet capture manager for the stick.

Commands:
  start     Start a background tcpdump capture.
            Default iface: br0 if up, else wlan0.
            Default out:   $CAP_DIR/cap-YYYYmmdd-HHMMSS.pcap
  stop      Stop the running capture (SIGINT, then TERM/KILL), chown the pcap.
  status    Show whether a capture is running, its interface/file/size/elapsed.
  summary   Summarize a pcap with tshark (-z conv,ip -z io,phs).
            Default: most recently modified pcap in $CAP_DIR.
  live      Foreground tcpdump -n -l on [iface] (optional BPF filter), Ctrl-C to stop.

State file: $STATE_FILE
EOF
}

ensure_dirs() {
    mkdir -p "$LOG_DIR" "$CAP_DIR"
    chown "$REAL_USER": "$LOG_DIR" 2>/dev/null || true
    chown "$REAL_USER": "$CAP_DIR" 2>/dev/null || true
    touch "$CAP_LOG" 2>/dev/null || true
    chown "$REAL_USER": "$CAP_LOG" 2>/dev/null || true
}

default_iface() {
    if ip -o link show dev br0 2>/dev/null | grep -q 'state UP'; then
        echo br0
    else
        echo wlan0
    fi
}

iface_exists() {
    ip link show dev "$1" >/dev/null 2>&1
}

fmt_elapsed() {
    local s="${1:-0}"
    if [ "$s" -lt 0 ] 2>/dev/null; then s=0; fi
    if [ "$s" -lt 60 ]; then
        printf '%ss' "$s"
    elif [ "$s" -lt 3600 ]; then
        printf '%dm %02ds' "$((s / 60))" "$((s % 60))"
    else
        printf '%dh %02dm %02ds' "$((s / 3600))" "$(((s % 3600) / 60))" "$((s % 60))"
    fi
}

load_state() {
    STATE_PID=""
    STATE_IFACE=""
    STATE_OUT=""
    STATE_START=""
    STATE_START_EPOCH=""
    STATE_FILTER=""
    if [ -f "$STATE_FILE" ]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                PID) STATE_PID="$v" ;;
                IFACE) STATE_IFACE="$v" ;;
                OUT) STATE_OUT="$v" ;;
                FILTER) STATE_FILTER="$v" ;;
                START) STATE_START="$v" ;;
                START_EPOCH) STATE_START_EPOCH="$v" ;;
            esac
        done < "$STATE_FILE"
    fi
}

pid_is_capture() {
    local pid="${1:-}"
    [ -n "$pid" ] || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/$pid/cmdline" ]; then
        tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'tcpdump' || return 1
    fi
    return 0
}

write_state() {
    local pid="$1" iface="$2" out="$3" filter="$4" start_human="$5" start_epoch="$6"
    {
        printf 'PID=%s\n' "$pid"
        printf 'IFACE=%s\n' "$iface"
        printf 'OUT=%s\n' "$out"
        printf 'FILTER=%s\n' "$filter"
        printf 'START=%s\n' "$start_human"
        printf 'START_EPOCH=%s\n' "$start_epoch"
    } > "$STATE_FILE"
    chown "$REAL_USER": "$STATE_FILE" 2>/dev/null || true
}

count_packets() {
    local file="$1" count=""
    if command -v capinfos >/dev/null 2>&1; then
        count="$(capinfos -c "$file" 2>/dev/null | awk -F'[:=]' 'tolower($1) ~ /number of packets/ {gsub(/[ \t]/,"",$2); print $2; exit}' || true)"
    fi
    if [ -z "$count" ] && command -v tcpdump >/dev/null 2>&1; then
        count="$(timeout 20 tcpdump -r "$file" -nn 2>/dev/null | wc -l || true)"
    fi
    echo "${count:-?}"
}

print_file_info() {
    local file="$1"
    [ -f "$file" ] || return 0
    local bytes human pkts
    bytes="$(stat -c '%s' "$file" 2>/dev/null || echo 0)"
    human="$(du -h "$file" 2>/dev/null | awk '{print $1}' || echo "${bytes}B")"
    pkts="$(count_packets "$file")"
    echo "File:    $file"
    echo "Size:    $human ($bytes bytes)"
    echo "Packets: $pkts"
}

cmd_start() {
    local iface="" out="" filter=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iface)
                [ "$#" -ge 2 ] || { echo "error: --iface requires an argument" >&2; exit 2; }
                iface="$2"; shift 2 ;;
            --out)
                [ "$#" -ge 2 ] || { echo "error: --out requires an argument" >&2; exit 2; }
                out="$2"; shift 2 ;;
            --filter)
                [ "$#" -ge 2 ] || { echo "error: --filter requires an argument" >&2; exit 2; }
                filter="$2"; shift 2 ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                echo "error: unknown start argument: $1" >&2
                usage >&2
                exit 2 ;;
        esac
    done

    ensure_dirs

    load_state
    if pid_is_capture "$STATE_PID"; then
        echo "error: capture already running (pid $STATE_PID, iface $STATE_IFACE, file $STATE_OUT)" >&2
        echo "Run '$(basename "$0") stop' first." >&2
        exit 1
    fi
    rm -f "$STATE_FILE"

    if ! command -v tcpdump >/dev/null 2>&1; then
        echo "error: tcpdump not found" >&2
        exit 1
    fi

    if [ -z "$iface" ]; then
        iface="$(default_iface)"
    fi
    if ! iface_exists "$iface"; then
        echo "error: interface '$iface' does not exist" >&2
        ip -br link 2>/dev/null >&2 || true
        exit 1
    fi

    if [ -z "$out" ]; then
        out="$CAP_DIR/cap-$(date +%Y%m%d-%H%M%S).pcap"
    fi
    local out_dir
    out_dir="$(dirname "$out")"
    mkdir -p "$out_dir"
    case "$out_dir" in
        "$LOG_DIR"|"$LOG_DIR"/*) chown "$REAL_USER": "$out_dir" 2>/dev/null || true ;;
    esac

    local cmd=(tcpdump -i "$iface" -s0 -U -w "$out")
    if [ -n "$filter" ]; then
        local filter_words=()
        read -r -a filter_words <<< "$filter"
        cmd+=("${filter_words[@]}")
    fi

    local start_human start_epoch
    start_human="$(date -Iseconds 2>/dev/null || date '+%Y-%m-%dT%H:%M:%S%z')"
    start_epoch="$(date +%s)"

    nohup "${cmd[@]}" >>"$CAP_LOG" 2>&1 </dev/null &
    local pid=$!
    disown "$pid" 2>/dev/null || true

    sleep 0.4
    if ! pid_is_capture "$pid"; then
        echo "error: tcpdump failed to start" >&2
        tail -n 15 "$CAP_LOG" >&2 || true
        rm -f "$STATE_FILE"
        exit 1
    fi

    write_state "$pid" "$iface" "$out" "$filter" "$start_human" "$start_epoch"
    [ -f "$out" ] && chown "$REAL_USER": "$out" 2>/dev/null || true

    echo "Capture started (pid $pid)."
    echo "Interface: $iface"
    echo "Filter:    ${filter:-(none)}"
    echo "File:      $out"
    echo "Watch:     tail -f '$out'  (or: $(basename "$0") live $iface ${filter})"
    echo "Stop:      $(basename "$0") stop"
}

cmd_stop() {
    load_state
    local pid="$STATE_PID" out="$STATE_OUT" iface="$STATE_IFACE"
    if [ -z "$pid" ] || ! pid_is_capture "$pid"; then
        rm -f "$STATE_FILE"
        echo "No capture running."
        if [ -n "$out" ] && [ -f "$out" ]; then
            chown "$REAL_USER": "$out" 2>/dev/null || true
            print_file_info "$out"
        fi
        return 0
    fi

    echo "Stopping capture (pid $pid, iface $iface)..."
    kill -INT "$pid" 2>/dev/null || true
    local i
    for i in $(seq 1 25); do
        if ! kill -0 "$pid" 2>/dev/null; then break; fi
        sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
        echo "Still running after SIGINT; sending SIGTERM..." >&2
        kill -TERM "$pid" 2>/dev/null || true
        for i in $(seq 1 10); do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            sleep 0.2
        done
    fi
    if kill -0 "$pid" 2>/dev/null; then
        echo "Still running after SIGTERM; sending SIGKILL..." >&2
        kill -KILL "$pid" 2>/dev/null || true
        sleep 0.2
    fi

    rm -f "$STATE_FILE"
    if [ -n "$out" ] && [ -f "$out" ]; then
        chown "$REAL_USER": "$out" 2>/dev/null || true
        print_file_info "$out"
    else
        echo "warning: capture file not found: ${out:-(unknown)}" >&2
    fi
    tail -n 5 "$CAP_LOG" 2>/dev/null || true
}

cmd_status() {
    load_state
    if [ -z "$STATE_PID" ]; then
        echo "Capture: not running (no state file)"
        return 0
    fi
    if pid_is_capture "$STATE_PID"; then
        local now elapsed bytes human
        now="$(date +%s)"
        elapsed="$((now - ${STATE_START_EPOCH:-$now}))"
        echo "Capture:   RUNNING"
        echo "PID:       $STATE_PID"
        echo "Interface: ${STATE_IFACE:-(unknown)}"
        echo "Filter:    ${STATE_FILTER:-(none)}"
        echo "File:      ${STATE_OUT:-(unknown)}"
        echo "Started:   ${STATE_START:-(unknown)} (elapsed $(fmt_elapsed "$elapsed"))"
        if [ -n "$STATE_OUT" ] && [ -f "$STATE_OUT" ]; then
            bytes="$(stat -c '%s' "$STATE_OUT" 2>/dev/null || echo 0)"
            human="$(du -h "$STATE_OUT" 2>/dev/null | awk '{print $1}' || echo "${bytes}B")"
            echo "Size:      $human ($bytes bytes)"
        else
            echo "Size:      file not created yet"
        fi
    else
        echo "Capture:   not running (stale state for pid $STATE_PID)"
        echo "Interface: ${STATE_IFACE:-(unknown)}"
        echo "File:      ${STATE_OUT:-(unknown)}"
        echo "Started:   ${STATE_START:-(unknown)}"
        if [ -n "$STATE_OUT" ] && [ -f "$STATE_OUT" ]; then
            print_file_info "$STATE_OUT"
        fi
        echo "Run '$(basename "$0") stop' to clean up stale state."
    fi
}

latest_pcap() {
    [ -d "$CAP_DIR" ] || return 0
    find "$CAP_DIR" -maxdepth 1 -type f \( -name '*.pcap' -o -name '*.pcapng' \) -printf '%T@ %p\n' 2>/dev/null \
        | sort -nr | head -n 1 | cut -d' ' -f2-
}

cmd_summary() {
    local file="${1:-}"
    if ! command -v tshark >/dev/null 2>&1; then
        echo "error: tshark not found." >&2
        echo "Hint: apt-get update && apt-get install -y tshark" >&2
        exit 1
    fi
    if [ -z "$file" ]; then
        file="$(latest_pcap || true)"
        if [ -z "$file" ]; then
            echo "error: no pcap files found in $CAP_DIR" >&2
            exit 1
        fi
    fi
    if [ ! -f "$file" ]; then
        echo "error: file not found: $file" >&2
        exit 1
    fi
    echo "=== Summary: $file ==="
    print_file_info "$file"
    echo
    tshark -r "$file" -q -z conv,ip -z io,phs
}

cmd_live() {
    local iface="" filter=""
    if [ "$#" -gt 0 ]; then
        iface="$1"; shift
    else
        iface="$(default_iface)"
    fi
    if [ "$#" -gt 0 ]; then
        filter="$*"
    fi
    if ! command -v tcpdump >/dev/null 2>&1; then
        echo "error: tcpdump not found" >&2
        exit 1
    fi
    if ! iface_exists "$iface"; then
        echo "error: interface '$iface' does not exist" >&2
        ip -br link 2>/dev/null >&2 || true
        exit 1
    fi
    local cmd=(tcpdump -n -l -i "$iface")
    if [ -n "$filter" ]; then
        local filter_words=()
        read -r -a filter_words <<< "$filter"
        cmd+=("${filter_words[@]}")
    fi
    echo "Live capture on $iface${filter:+ (filter: $filter)} - Ctrl-C to stop." >&2
    exec "${cmd[@]}"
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
    summary)
        shift
        [ "$#" -le 1 ] || { echo "error: summary takes at most one FILE argument" >&2; exit 2; }
        cmd_summary "$@" ;;
    live)
        shift
        cmd_live "$@" ;;
    -h|--help|help)
        usage ;;
    *)
        echo "error: unknown command: $1" >&2
        usage >&2
        exit 2 ;;
esac

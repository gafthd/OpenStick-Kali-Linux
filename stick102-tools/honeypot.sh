#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
PID_FILE="$LOG_DIR/honeypot.pid"
LOG_FILE="$LOG_DIR/honeypot.log"
ERR_FILE="$LOG_DIR/honeypot-stderr.log"
PY_SCRIPT="$TOOLS_DIR/honeypot.py"

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6 || true)"

usage() {
    cat <<'EOF'
Usage:
  honeypot.sh start [--standard] [--http-port N] [--ssh-port N]
                    [--ftp-port N] [--telnet-port N]
  honeypot.sh stop
  honeypot.sh status
  honeypot.sh log [-f] [N]
  honeypot.sh --help

Lightweight multi-service honeypot (HTTP, SSH, FTP, Telnet) with logging.

Start defaults (unprivileged, high ports):
  HTTP 8080, SSH 2222, FTP 2121, Telnet 2323

Options for 'start':
  --standard         bind HTTP 80, FTP 21, Telnet 23 (SSH remains 2222);
                     re-executes through sudo because low ports need root
  --http-port N      override HTTP port
  --ssh-port N       override SSH port
  --ftp-port N       override FTP port
  --telnet-port N    override Telnet port

Actions:
  stop               stop the running honeypot
  status             show pid/alive state, ports and recent log tail
  log [-f] [N]       print last N log lines (default 40); -f follows

Files (under $TOOLS_DIR/logs):
  honeypot.pid
  honeypot.log
  honeypot-stderr.log

WARNING: Only run a honeypot on networks you own or are explicitly authorized
to test. For a fuller interactive SSH/Telnet honeypot (Cowrie), see
`install-toolkit.sh blue`.
EOF
}

is_alive() {
    local pid="${1:-}" state=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -d "/proc/$pid" ]] || return 1
    state="$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $1}' || true)"
    [[ -n "$state" && "$state" != "Z" ]]
}

read_pid() {
    if [[ -f "$PID_FILE" ]]; then
        tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true
    fi
}

validate_port() {
    local label="$1" val="$2"
    if ! [[ "$val" =~ ^[0-9]{1,5}$ ]]; then
        echo "ERROR: invalid $label '$val' (expected 1-65535)" >&2
        exit 2
    fi
    if (( 10#$val < 1 || 10#$val > 65535 )); then
        echo "ERROR: invalid $label '$val' (expected 1-65535)" >&2
        exit 2
    fi
}

signal_pid() {
    local sig="$1" pid="$2"
    if kill -s "$sig" "$pid" 2>/dev/null; then
        return 0
    fi
    if sudo -n kill -s "$sig" "$pid" 2>/dev/null; then
        return 0
    fi
    return 1
}

if [[ $# -eq 0 ]]; then
    usage >&2
    exit 1
fi

ACTION="$1"

if [[ "$ACTION" == "start" && $# -gt 1 ]]; then
    for maybe_standard in "${@:2}"; do
        if [[ "$maybe_standard" == "--standard" ]]; then
            if [[ $EUID -ne 0 ]]; then
                exec sudo -- "$SCRIPT_PATH" "$@"
            fi
            break
        fi
    done
fi

shift

case "$ACTION" in
    -h|--help|help)
        usage
        exit 0
        ;;
    start)
        STD=0
        HTTP_PORT=8080
        SSH_PORT=2222
        FTP_PORT=2121
        TELNET_PORT=2323
        HTTP_SET=0
        SSH_SET=0
        FTP_SET=0
        TELNET_SET=0

        while (( $# > 0 )); do
            case "$1" in
                --standard)
                    STD=1
                    shift
                    ;;
                --http-port)
                    [[ $# -ge 2 ]] || { echo "ERROR: --http-port requires a value" >&2; exit 2; }
                    HTTP_PORT="$2"
                    HTTP_SET=1
                    shift 2
                    ;;
                --http-port=*)
                    HTTP_PORT="${1#*=}"
                    HTTP_SET=1
                    shift
                    ;;
                --ssh-port)
                    [[ $# -ge 2 ]] || { echo "ERROR: --ssh-port requires a value" >&2; exit 2; }
                    SSH_PORT="$2"
                    SSH_SET=1
                    shift 2
                    ;;
                --ssh-port=*)
                    SSH_PORT="${1#*=}"
                    SSH_SET=1
                    shift
                    ;;
                --ftp-port)
                    [[ $# -ge 2 ]] || { echo "ERROR: --ftp-port requires a value" >&2; exit 2; }
                    FTP_PORT="$2"
                    FTP_SET=1
                    shift 2
                    ;;
                --ftp-port=*)
                    FTP_PORT="${1#*=}"
                    FTP_SET=1
                    shift
                    ;;
                --telnet-port)
                    [[ $# -ge 2 ]] || { echo "ERROR: --telnet-port requires a value" >&2; exit 2; }
                    TELNET_PORT="$2"
                    TELNET_SET=1
                    shift 2
                    ;;
                --telnet-port=*)
                    TELNET_PORT="${1#*=}"
                    TELNET_SET=1
                    shift
                    ;;
                -h|--help)
                    usage
                    exit 0
                    ;;
                *)
                    echo "ERROR: unknown start option: $1" >&2
                    exit 2
                    ;;
            esac
        done

        if (( STD )); then
            (( HTTP_SET )) || HTTP_PORT=80
            (( FTP_SET )) || FTP_PORT=21
            (( TELNET_SET )) || TELNET_PORT=23
            # SSH deliberately stays 2222 so dropbear on 22 is untouched.
        fi

        validate_port "--http-port" "$HTTP_PORT"
        validate_port "--ssh-port" "$SSH_PORT"
        validate_port "--ftp-port" "$FTP_PORT"
        validate_port "--telnet-port" "$TELNET_PORT"

        if [[ ! -f "$PY_SCRIPT" ]]; then
            echo "ERROR: honeypot python script not found: $PY_SCRIPT" >&2
            exit 1
        fi
        if ! command -v python3 >/dev/null 2>&1; then
            echo "ERROR: python3 not found" >&2
            exit 1
        fi

        if ! mkdir -p "$LOG_DIR" 2>/dev/null; then
            echo "ERROR: cannot create log directory: $LOG_DIR" >&2
            exit 1
        fi

        existing_pid="$(read_pid || true)"
        if [[ -n "$existing_pid" ]] && is_alive "$existing_pid"; then
            echo "ERROR: honeypot is already running (pid $existing_pid)" >&2
            exit 1
        fi
        if [[ -f "$PID_FILE" ]]; then
            rm -f "$PID_FILE" 2>/dev/null || sudo -n rm -f "$PID_FILE" 2>/dev/null || true
        fi

        PY_ARGS=(
            --http-port "$HTTP_PORT"
            --ssh-port "$SSH_PORT"
            --ftp-port "$FTP_PORT"
            --telnet-port "$TELNET_PORT"
            --log "$LOG_FILE"
        )
        if (( STD )); then
            PY_ARGS+=(--standard)
        fi

        if command -v setsid >/dev/null 2>&1; then
            nohup setsid python3 -u "$PY_SCRIPT" "${PY_ARGS[@]}" </dev/null >/dev/null 2>"$ERR_FILE" &
        else
            nohup python3 -u "$PY_SCRIPT" "${PY_ARGS[@]}" </dev/null >/dev/null 2>"$ERR_FILE" &
        fi
        pid=$!
        echo "$pid" > "$PID_FILE"
        sleep 0.5

        if ! is_alive "$pid"; then
            echo "ERROR: honeypot failed to start." >&2
            if [[ -s "$ERR_FILE" ]]; then
                sed 's/^/  /' "$ERR_FILE" >&2 || true
            fi
            rm -f "$PID_FILE" 2>/dev/null || true
            exit 1
        fi

        if [[ $EUID -eq 0 && -n "$REAL_USER" && "$REAL_USER" != "root" ]]; then
            touch "$LOG_FILE" "$ERR_FILE" 2>/dev/null || true
            chown "$REAL_USER:" "$LOG_DIR" "$PID_FILE" "$LOG_FILE" "$ERR_FILE" 2>/dev/null || true
        fi

        echo "Honeypot started (pid $pid)."
        printf 'Listening on 0.0.0.0: HTTP %s | SSH %s | FTP %s | Telnet %s\n' \
            "$HTTP_PORT" "$SSH_PORT" "$FTP_PORT" "$TELNET_PORT"
        reach_ip="$(ip -4 -o addr show dev br0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
        reach_ip="${reach_ip:-172.16.0.1}"
        echo "Reachability from USB/AP clients: $reach_ip (br0)"
        printf '  HTTP   : http://%s:%s/\n' "$reach_ip" "$HTTP_PORT"
        printf '  SSH    : ssh -p %s user@%s\n' "$SSH_PORT" "$reach_ip"
        printf '  FTP    : ftp://%s:%s/\n' "$reach_ip" "$FTP_PORT"
        printf '  Telnet : %s %s\n' "$reach_ip" "$TELNET_PORT"
        echo "Log    : $LOG_FILE"
        echo "WARNING: Only run this honeypot on networks you own or are explicitly authorized to test."
        echo "For a fuller SSH/Telnet honeypot (Cowrie), see install-toolkit.sh blue."
        exit 0
        ;;

    stop)
        if (( $# > 0 )); then
            echo "ERROR: stop takes no arguments" >&2
            exit 2
        fi
        stop_pid="$(read_pid || true)"
        if [[ -z "$stop_pid" ]]; then
            echo "Honeypot is not running."
            if [[ -f "$PID_FILE" ]]; then
                rm -f "$PID_FILE" 2>/dev/null || sudo -n rm -f "$PID_FILE" 2>/dev/null || true
            fi
            exit 0
        fi
        if ! is_alive "$stop_pid"; then
            echo "Honeypot is not running (removing stale pid file, pid $stop_pid)."
            rm -f "$PID_FILE" 2>/dev/null || sudo -n rm -f "$PID_FILE" 2>/dev/null || true
            exit 0
        fi
        if ! signal_pid TERM "$stop_pid"; then
            echo "ERROR: cannot signal pid $stop_pid (permission denied?)." >&2
            exit 1
        fi
        for _ in {1..25}; do
            if ! is_alive "$stop_pid"; then
                break
            fi
            sleep 0.2
        done
        if is_alive "$stop_pid"; then
            echo "Process did not exit on SIGTERM; sending SIGKILL..." >&2
            signal_pid KILL "$stop_pid" || true
            sleep 0.3
        fi
        if is_alive "$stop_pid"; then
            echo "ERROR: failed to stop pid $stop_pid." >&2
            exit 1
        fi
        rm -f "$PID_FILE" 2>/dev/null || sudo -n rm -f "$PID_FILE" 2>/dev/null || true
        echo "Honeypot stopped (pid $stop_pid)."
        exit 0
        ;;

    status)
        if (( $# > 0 )); then
            echo "ERROR: status takes no arguments" >&2
            exit 2
        fi
        status_pid="$(read_pid || true)"
        echo "Honeypot status:"
        if [[ -n "$status_pid" ]] && is_alive "$status_pid"; then
            echo "  state : running (alive)"
            echo "  pid   : $status_pid"
            cmdline="$(tr '\0' ' ' < "/proc/$status_pid/cmdline" 2>/dev/null || true)"
            printf '  ports :'
            for svc in http ssh ftp telnet; do
                port="$(printf '%s\n' "$cmdline" | sed -E -n "s/.*--${svc}-port[ =]([0-9]+).*/\1/p" | head -n1 || true)"
                printf ' %s=%s' "${svc^^}" "${port:-?}"
            done
            printf '\n'
            if [[ "$cmdline" == *"--standard"* ]]; then
                echo "  mode  : --standard (root, low ports)"
            else
                echo "  mode  : default high ports"
            fi
            echo "  log   : $LOG_FILE"
            if [[ -s "$LOG_FILE" ]]; then
                echo "  log tail (last 5):"
                tail -n 5 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || true
            elif [[ -f "$LOG_FILE" ]]; then
                echo "  log tail: (log file is empty)"
            else
                echo "  log tail: (log file not created yet)"
            fi
            if [[ -s "$ERR_FILE" ]]; then
                echo "  stderr tail (last 5):"
                tail -n 5 "$ERR_FILE" 2>/dev/null | sed 's/^/    /' || true
            fi
        else
            if [[ -n "$status_pid" ]]; then
                echo "  state : stopped (stale pid file, pid $status_pid not running)"
                echo "  pid   : $status_pid (stale)"
            else
                echo "  state : stopped"
                echo "  pid   : (none)"
            fi
            echo "  ports : (not listening)"
            if [[ -s "$LOG_FILE" ]]; then
                echo "  log tail (last 5):"
                tail -n 5 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' || true
            elif [[ -f "$LOG_FILE" ]]; then
                echo "  log   : $LOG_FILE (empty)"
            else
                echo "  log   : $LOG_FILE (not created yet)"
            fi
        fi
        exit 0
        ;;

    log)
        FOLLOW=0
        LINES=40
        while (( $# > 0 )); do
            case "$1" in
                -f|--follow)
                    FOLLOW=1
                    shift
                    ;;
                -h|--help)
                    usage
                    exit 0
                    ;;
                *)
                    if [[ "$1" =~ ^[0-9]+$ ]]; then
                        LINES=$(( 10#$1 ))
                        shift
                    else
                        echo "ERROR: invalid log argument: $1" >&2
                        exit 2
                    fi
                    ;;
            esac
        done
        if [[ ! -f "$LOG_FILE" ]]; then
            echo "No log file yet: $LOG_FILE" >&2
            exit 1
        fi
        if (( FOLLOW )); then
            echo "Following $LOG_FILE (last $LINES lines; Ctrl-C to stop)..." >&2
            tail -n "$LINES" -f "$LOG_FILE"
        else
            tail -n "$LINES" "$LOG_FILE"
        fi
        exit 0
        ;;

    *)
        echo "ERROR: unknown command: $ACTION" >&2
        usage >&2
        exit 2
        ;;
esac

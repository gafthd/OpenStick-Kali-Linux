#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# captive-portal.sh - wrapper for the tiny fake Wi-Fi login portal.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
PORTAL_PY="$TOOLS_DIR/portal/captive_portal.py"
PORTAL_HTML="$TOOLS_DIR/portal/index.html"

usage() {
    cat <<'EOF'
captive-portal.sh - tiny fake Wi-Fi login portal (authorized simulations only)

USAGE
  captive-portal.sh [--port N] [--background] [--pidfile FILE] [--log FILE]
                    [--bind ADDR] [--help]

OPTIONS
  --port N        TCP port to listen on (default: 80). Ports below 1024
                  re-exec the script through sudo so binding works.
  --background    Detach the Python server (setsid/nohup), write its PID to
                  the pidfile, and return. Its stdout/stderr goes to
                  logs/portal-stderr.log.
  --pidfile FILE  PID file for --background (default: logs/portal.pid)
  --log FILE      Submission log file (default: logs/portal.log)
  --bind ADDR     Address to bind (default: 0.0.0.0)
  -h, --help      Show this help and exit (works as a normal user)

BEHAVIOUR
  * Serves portal/index.html on GET / and any unknown path. The page has
    fields username, password and email and POSTs to /login.
  * POST /login logs timestamp, client IP, User-Agent and all submitted
    form fields (query and body) to the submission log, then shows a
    "Connected" page that does not claim real network access.
  * Common captive-portal probe URLs (/generate_204, /gen_204,
    /hotspot-detect.html, /connecttest.txt, /ncsi.txt, /canonical.html)
    return 302 to http://<Host header or --answer-ip>/.
  * /favicon.ico returns 204. No external requests are made.
  * Foreground mode runs until Ctrl-C and terminates the server cleanly.
  * The submission log may contain credentials; it is created mode 0600.

EXAMPLES
  captive-portal.sh                         # foreground on port 80 (sudo used)
  captive-portal.sh --port 8080             # foreground, no root needed
  captive-portal.sh --background --port 80  # daemon on port 80, pid in logs/portal.pid
  sudo tail -f /home/user/tools/logs/portal.log

CAVEATS
  * Ports below 1024 require root; the wrapper re-execs via sudo.
  * This is a simulation tool. Do not use it to collect real credentials
    without explicit written authorization from the network owner and
    all participants. Logged data is sensitive; delete logs after the
    exercise.

AUTHORIZATION
  Only use this portal on networks you own or are explicitly authorized
  to test, as part of an approved phishing/red-team simulation.
EOF
}

die() {
    echo "captive-portal.sh: $*" >&2
    exit 1
}

PORT="80"
BACKGROUND=0
PIDFILE=""
LOG=""
BIND="0.0.0.0"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --port)
            [ "$#" -ge 2 ] || die "--port requires a value"
            PORT="$2"
            shift 2
            ;;
        --port=*)
            PORT="${1#*=}"
            shift
            ;;
        --background)
            BACKGROUND=1
            shift
            ;;
        --pidfile)
            [ "$#" -ge 2 ] || die "--pidfile requires a file path"
            PIDFILE="$2"
            shift 2
            ;;
        --pidfile=*)
            PIDFILE="${1#*=}"
            shift
            ;;
        --log)
            [ "$#" -ge 2 ] || die "--log requires a file path"
            LOG="$2"
            shift 2
            ;;
        --log=*)
            LOG="${1#*=}"
            shift
            ;;
        --bind)
            [ "$#" -ge 2 ] || die "--bind requires an address"
            BIND="$2"
            shift 2
            ;;
        --bind=*)
            BIND="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "captive-portal.sh: unknown argument: $1" >&2
            echo "Try 'captive-portal.sh --help' for usage." >&2
            exit 1
            ;;
    esac
done

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then
    die "--port must be an integer between 1 and 65535"
fi
[ -n "$BIND" ] || die "--bind cannot be empty"
case "$BIND" in
    *[!A-Za-z0-9.:_\-\[\]]*) die "invalid --bind address: $BIND" ;;
esac

if [ -z "$LOG" ]; then
    LOG="$LOGS_DIR/portal.log"
else
    case "$LOG" in
        /*) ;;
        *) LOG="$PWD/$LOG" ;;
    esac
fi
if [ -z "$PIDFILE" ]; then
    PIDFILE="$LOGS_DIR/portal.pid"
else
    case "$PIDFILE" in
        /*) ;;
        *) PIDFILE="$PWD/$PIDFILE" ;;
    esac
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: 'python3' is required but not installed." >&2
    echo "Install with: sudo apt-get update && sudo apt-get install -y python3" >&2
    exit 1
fi
[ -f "$PORTAL_PY" ] || die "missing helper: $PORTAL_PY"
[ -f "$PORTAL_HTML" ] || die "missing login page: $PORTAL_HTML"

# Binding privileged ports requires root. Re-exec through sudo before any
# files are created so ownership handling in the root branch is consistent.
if [ "$PORT" -lt 1024 ] && [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi

SUDO_PREFIX=()
if [ "$(id -u)" -ne 0 ]; then
    # Ports >= 1024 can run as the normal user; only use sudo for cleanup
    # checks of root-owned pidfiles if needed.
    SUDO_PREFIX=(sudo)
fi

mkdir -p "$LOGS_DIR"
LOG_DIR="$(dirname "$LOG")"
if [ ! -d "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ] && [ -d "$LOG_DIR" ]; then
        chown "$REAL_USER": "$LOG_DIR" 2>/dev/null || true
    fi
fi
PID_DIR="$(dirname "$PIDFILE")"
if [ ! -d "$PID_DIR" ]; then
    mkdir -p "$PID_DIR" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ] && [ -d "$PID_DIR" ]; then
        chown "$REAL_USER": "$PID_DIR" 2>/dev/null || true
    fi
fi
STDERR_LOG="$LOGS_DIR/portal-stderr.log"

if [ "$(id -u)" -eq 0 ]; then
    chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true
fi

prepare_log_file() {
    local f="$1" existed=0
    if [ -e "$f" ]; then existed=1; fi
    umask 077
    touch "$f"
    chmod 600 "$f" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ]; then
        chown "$REAL_USER": "$f" 2>/dev/null || true
    fi
    : "$existed"
}

prepare_log_file "$LOG"
prepare_log_file "$STDERR_LOG"

print_start_info() {
    local url_host url_suffix
    if [ "$PORT" = "80" ]; then
        url_suffix=""
    else
        url_suffix=":$PORT"
    fi
    if [ "$BIND" = "0.0.0.0" ] || [ "$BIND" = "::" ]; then
        url_host="172.16.0.1"
    else
        url_host="$BIND"
    fi
    echo "Captive portal URL : http://${url_host}${url_suffix}/"
    echo "Local bind         : ${BIND}:${PORT}"
    echo "Login page         : $PORTAL_HTML"
    echo "Submission log     : $LOG"
}

pid_alive() {
    local pid="$1"
    [ -n "$pid" ] || return 1
    if kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    if [ "${#SUDO_PREFIX[@]}" -gt 0 ]; then
        sudo kill -0 "$pid" 2>/dev/null && return 0
    fi
    return 1
}

if [ "$BACKGROUND" -eq 1 ]; then
    if [ -f "$PIDFILE" ]; then
        OLD_PID="$(cat "$PIDFILE" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$OLD_PID" ] && pid_alive "$OLD_PID"; then
            echo "Error: captive portal already running (pid $OLD_PID, pidfile $PIDFILE)." >&2
            echo "Stop it with: sudo kill $OLD_PID   (or kill $OLD_PID if owned by you)" >&2
            exit 1
        fi
        rm -f "$PIDFILE" 2>/dev/null || sudo rm -f "$PIDFILE" 2>/dev/null || true
    fi

    {
        printf 'Starting captive portal on %s:%s\n' "$BIND" "$PORT"
    } >> "$STDERR_LOG" 2>/dev/null || true

    if command -v setsid >/dev/null 2>&1; then
        setsid nohup python3 "$PORTAL_PY" \
            --port "$PORT" --bind "$BIND" --log "$LOG" --html "$PORTAL_HTML" \
            --answer-ip 172.16.0.1 \
            >> "$STDERR_LOG" 2>&1 < /dev/null &
    else
        nohup python3 "$PORTAL_PY" \
            --port "$PORT" --bind "$BIND" --log "$LOG" --html "$PORTAL_HTML" \
            --answer-ip 172.16.0.1 \
            >> "$STDERR_LOG" 2>&1 < /dev/null &
    fi
    PORTAL_PID=$!
    printf '%s\n' "$PORTAL_PID" > "$PIDFILE"
    chmod 644 "$PIDFILE" 2>/dev/null || true
    if [ "$(id -u)" -eq 0 ]; then
        chown "$REAL_USER": "$PIDFILE" 2>/dev/null || true
        chown "$REAL_USER": "$STDERR_LOG" 2>/dev/null || true
        chown "$REAL_USER": "$LOG" 2>/dev/null || true
    fi

    sleep 0.4
    if ! pid_alive "$PORTAL_PID"; then
        echo "Error: captive portal failed to start (process exited)." >&2
        if [ -f "$STDERR_LOG" ]; then
            echo "--- $STDERR_LOG (tail) ---" >&2
            tail -n 15 "$STDERR_LOG" >&2 || true
        fi
        rm -f "$PIDFILE" 2>/dev/null || true
        exit 1
    fi

    echo "Captive portal running in background (pid $PORTAL_PID)."
    print_start_info
    echo "Server stdout/stderr: $STDERR_LOG"
    echo "PID file            : $PIDFILE"
    echo "Stop with           : sudo kill $PORTAL_PID   (or kill $PORTAL_PID if owned by you)"
    echo "Submitted fields (if any) are appended to the submission log above."
    exit 0
fi

# Foreground mode: run the server as a child, forward INT/TERM and wait.
CHILD_PID=""
cleanup_foreground() {
    local sig="$1"
    if [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null; then
        kill -TERM "$CHILD_PID" 2>/dev/null || true
    fi
}
trap 'cleanup_foreground INT' INT
trap 'cleanup_foreground TERM' TERM

echo "Starting captive portal in foreground (Ctrl-C to stop)..."
print_start_info
echo "Submission log may contain credentials; file mode is 0600."
echo

python3 "$PORTAL_PY" \
    --port "$PORT" --bind "$BIND" --log "$LOG" --html "$PORTAL_HTML" \
    --answer-ip 172.16.0.1 &
CHILD_PID=$!

set +e
wait "$CHILD_PID"
RC=$?
set -e
CHILD_PID=""
trap - INT TERM
exit "$RC"

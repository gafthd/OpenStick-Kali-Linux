#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# wpa-audit.sh - passive WPA/WPA2 handshake / PMKID capture helper.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
MONITOR="$TOOLS_DIR/monitor-mode.sh"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"

usage() {
    cat <<'EOF'
wpa-audit.sh - passive WPA/WPA2 handshake & PMKID capture helper

USAGE
  wpa-audit.sh [--seconds N] [--out FILE] [--iface wlan0] [--install] [--help]

OPTIONS
  --seconds N     Stop capturing after N seconds. Without this option the
                  capture runs until Ctrl-C (and restores the radio).
  --out FILE      Output pcap file. Default:
                  /home/user/tools/logs/wpa-YYYYMMDD-HHMMSS.pcap
  --iface IFACE   Wireless interface (default: wlan0)
  --install       If hcxpcapngtool or aircrack-ng are missing, run
                  "sudo apt-get update && sudo apt-get install -y
                  --no-install-recommends aircrack-ng hcxtools" first.
                  Without --install the script prints the command and
                  continues with the passive capture.
  -h, --help      Show this help and exit

WHAT IT DOES
  1. Starts monitor mode via monitor-mode.sh start (saves and later
     restores the current Wi-Fi mode).
  2. Captures full frames with tcpdump to FILE.
  3. Stops monitor mode and restores the radio (trap on EXIT/INT/TERM).
  4. If hcxpcapngtool is installed, converts FILE to FILE.hc22000 and
     prints a summary/size.
  5. Prints cracking next steps. Exit status is 0 even if no handshake
     or PMKID was captured; non-zero only on setup/capture/restore errors.

EXAMPLES
  wpa-audit.sh
  wpa-audit.sh --seconds 120
  wpa-audit.sh --seconds 300 --out /home/user/tools/logs/office-wpa.pcap --install
  sudo tshark -r /home/user/tools/logs/wpa-20270101-120000.pcap

CAVEATS
  * wcn36xx cannot inject frames and has one 2.4 GHz radio; capture is
    passive only. A WPA handshake or PMKID appears only when a client
    actively associates/reconnects while you are capturing.
  * Wi-Fi uplink/AP is off while monitor mode is active and restored
    automatically afterwards (takes roughly 20-40 seconds).
  * pcap files can be large; check free space on the stick.
  * Cracking on the 4xCortex-A53 CPU is slow. rockyou.txt may not exist
    on this image (check /usr/share/wordlists; install wordlists if
    needed).

AUTHORIZATION
  Only capture and audit Wi-Fi networks you own or have explicit written
  permission to test. Capturing other users' traffic or cracking
  networks without authorization may be illegal.
EOF
}

die() {
    echo "wpa-audit.sh: $*" >&2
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

if [ "$(id -u)" -ne 0 ]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi

SECONDS_ARG=""
OUT=""
IFACE="wlan0"
DO_INSTALL=0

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
        --out)
            [ "$#" -ge 2 ] || die "--out requires a file path"
            OUT="$2"
            shift 2
            ;;
        --out=*)
            OUT="${1#*=}"
            shift
            ;;
        --iface)
            [ "$#" -ge 2 ] || die "--iface requires an interface name"
            IFACE="$2"
            shift 2
            ;;
        --iface=*)
            IFACE="${1#*=}"
            shift
            ;;
        --install)
            DO_INSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "wpa-audit.sh: unknown argument: $1" >&2
            echo "Try 'wpa-audit.sh --help' for usage." >&2
            exit 1
            ;;
    esac
done

[ -n "$IFACE" ] || die "--iface cannot be empty"
if [ -n "$SECONDS_ARG" ]; then
    if ! [[ "$SECONDS_ARG" =~ ^[1-9][0-9]*$ ]]; then
        die "--seconds must be a positive integer"
    fi
fi

need_cmd() {
    local cmd="$1" hint="$2"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: '$cmd' is required but not installed." >&2
        echo "Install with: $hint" >&2
        exit 1
    fi
}

need_cmd tcpdump "sudo apt-get update && sudo apt-get install -y tcpdump"
if [ -n "$SECONDS_ARG" ]; then
    need_cmd timeout "sudo apt-get update && sudo apt-get install -y coreutils"
fi
if [ ! -x "$MONITOR" ]; then
    echo "Error: monitor-mode.sh not found or not executable: $MONITOR" >&2
    echo "wpa-audit.sh needs monitor-mode.sh in the same tools directory ($TOOLS_DIR)." >&2
    exit 1
fi

mkdir -p "$LOGS_DIR"
chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true

if [ -z "$OUT" ]; then
    OUT="$LOGS_DIR/wpa-$(date +%Y%m%d-%H%M%S).pcap"
else
    case "$OUT" in
        /*) ;;
        *) OUT="$PWD/$OUT" ;;
    esac
fi
OUT_DIR="$(dirname "$OUT")"
if [ ! -d "$OUT_DIR" ]; then
    die "output directory does not exist: $OUT_DIR"
fi

if [ "$DO_INSTALL" -eq 1 ]; then
    MISSING=0
    command -v hcxpcapngtool >/dev/null 2>&1 || MISSING=1
    command -v aircrack-ng >/dev/null 2>&1 || MISSING=1
    if [ "$MISSING" -eq 1 ]; then
        if ! command -v apt-get >/dev/null 2>&1; then
            echo "Error: apt-get not found; install aircrack-ng and hcxtools manually." >&2
            exit 1
        fi
        echo "Installing aircrack-ng and hcxtools (apt-get update + install)..."
        if ! sudo apt-get update; then
            echo "Error: apt-get update failed." >&2
            exit 1
        fi
        if ! sudo apt-get install -y --no-install-recommends aircrack-ng hcxtools; then
            echo "Error: apt-get install aircrack-ng hcxtools failed." >&2
            exit 1
        fi
    else
        echo "aircrack-ng and hcxpcapngtool are already installed."
    fi
else
    if ! command -v hcxpcapngtool >/dev/null 2>&1 || ! command -v aircrack-ng >/dev/null 2>&1; then
        echo "Note: hcxpcapngtool and/or aircrack-ng are not installed."
        echo "      Install later with: sudo apt-get update && sudo apt-get install -y --no-install-recommends aircrack-ng hcxtools"
        echo "      (or re-run this script with --install). Capture will continue with tcpdump."
    fi
fi

STARTED=0
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    # Do not let another signal cut the Wi-Fi restore short.
    trap '' INT TERM
    if [ "${STARTED:-0}" -eq 1 ]; then
        echo "Stopping monitor mode and restoring saved Wi-Fi mode..." >&2
        "$MONITOR" stop --iface "$IFACE" || echo "Warning: failed to restore Wi-Fi; run: monitor-mode.sh stop --iface $IFACE" >&2
    fi
    if [ -f "$OUT" ]; then
        chown "$REAL_USER": "$OUT" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Preparing monitor mode on $IFACE for passive WPA/PMKID capture..."
if ! "$MONITOR" start --iface "$IFACE"; then
    echo "Error: monitor-mode.sh start failed." >&2
    exit 1
fi
STARTED=1

echo
echo "Capturing full frames to: $OUT"
echo "Passive only (no injection, 2.4 GHz); a client must (re)connect during capture."
CAP_RC=0
if [ -n "$SECONDS_ARG" ]; then
    echo "Stopping after ${SECONDS_ARG}s (Ctrl-C stops early)."
    sudo timeout --signal=INT "$SECONDS_ARG" tcpdump -i "$IFACE" -s0 -U -w "$OUT" || CAP_RC=$?
else
    echo "Press Ctrl-C to stop (monitor mode and Wi-Fi are restored automatically)."
    sudo tcpdump -i "$IFACE" -s0 -U -w "$OUT" || CAP_RC=$?
fi

case "$CAP_RC" in
    0|124|130|143)
        ;;
    *)
        echo "Error: tcpdump exited with status $CAP_RC." >&2
        exit "$CAP_RC"
        ;;
esac

if [ ! -f "$OUT" ]; then
    echo "Error: capture file was not created: $OUT" >&2
    exit 1
fi

echo
echo "Stopping monitor mode and restoring saved Wi-Fi mode..."
STOP_RC=0
"$MONITOR" stop --iface "$IFACE" || STOP_RC=$?
STARTED=0
if [ "$STOP_RC" -ne 0 ]; then
    echo "Warning: failed to restore Wi-Fi automatically; run: monitor-mode.sh stop --iface $IFACE" >&2
fi

chown "$REAL_USER": "$OUT" 2>/dev/null || true
SIZE_BYTES="$(stat -c '%s' "$OUT" 2>/dev/null || wc -c < "$OUT")"
SIZE_HUMAN="$(du -h "$OUT" 2>/dev/null | awk '{print $1}' || true)"
echo "Capture complete: $OUT (${SIZE_BYTES} bytes${SIZE_HUMAN:+, $SIZE_HUMAN})"

HASH_OUT="$OUT.hc22000"
HASH_READY=0

if command -v hcxpcapngtool >/dev/null 2>&1; then
    echo
    echo "Converting capture to hashcat 22000 format with hcxpcapngtool..."
    HCX_LOG="$(mktemp "${TMPDIR:-/tmp}/wpa-hcx.XXXXXX")"
    HCX_RC=0
    sudo hcxpcapngtool -o "$HASH_OUT" "$OUT" >"$HCX_LOG" 2>&1 || HCX_RC=$?
    TOTAL_LINES="$(wc -l < "$HCX_LOG" | tr -d ' ')"
    if [ "$TOTAL_LINES" -gt 0 ]; then
        echo "hcxpcapngtool summary:"
        if [ "$TOTAL_LINES" -le 15 ]; then
            sed 's/^/  /' "$HCX_LOG"
        else
            grep -Ei 'summary|EAPOL pairs written|PMKID written|handshake|hash file|error' "$HCX_LOG" | tail -n 20 | sed 's/^/  /' || true
            EAPOL_COUNT="$(grep -ci 'EAPOL' "$HCX_LOG" || true)"
            PMKID_COUNT="$(grep -ci 'PMKID' "$HCX_LOG" || true)"
            echo "  (lines mentioning EAPOL: ${EAPOL_COUNT:-0}; lines mentioning PMKID: ${PMKID_COUNT:-0})"
        fi
    fi
    rm -f "$HCX_LOG"
    if [ -f "$HASH_OUT" ]; then
        chown "$REAL_USER": "$HASH_OUT" 2>/dev/null || true
        HASH_BYTES="$(stat -c '%s' "$HASH_OUT" 2>/dev/null || echo 0)"
        HASH_HUMAN="$(du -h "$HASH_OUT" 2>/dev/null | awk '{print $1}' || true)"
        if [ "$HASH_BYTES" -gt 0 ]; then
            HASH_READY=1
            echo "Hashcat 22000 file: $HASH_OUT (${HASH_BYTES} bytes${HASH_HUMAN:+, $HASH_HUMAN})"
        else
            echo "No handshake/PMKID hash material found: $HASH_OUT is empty."
        fi
    else
        echo "hcxpcapngtool produced no hash file (rc=$HCX_RC)."
    fi
else
    echo
    echo "hcxpcapngtool is not installed; skipping 22000 conversion."
    echo "Install with: sudo apt-get update && sudo apt-get install -y --no-install-recommends aircrack-ng hcxtools"
    echo "Then convert with: hcxpcapngtool -o \"$HASH_OUT\" \"$OUT\""
fi

echo
echo "Next steps:"
if [ "$HASH_READY" -eq 1 ]; then
    echo "  Crack the hash with aircrack-ng (if installed):"
    echo "    aircrack-ng -w /usr/share/wordlists/rockyou.txt \"$HASH_OUT\""
    echo "  Note: /usr/share/wordlists/rockyou.txt may not exist on this image;"
    echo "        check /usr/share/wordlists or install the wordlists package."
    echo "  With hashcat (if installed): hashcat -m 22000 \"$HASH_OUT\" <wordlist>"
else
    echo "  No usable handshake/PMKID hash was produced yet. To get one, capture while"
    echo "  a client connects/reconnects, then convert:"
    echo "    hcxpcapngtool -o \"$HASH_OUT\" \"$OUT\""
    echo "    aircrack-ng -w /usr/share/wordlists/rockyou.txt \"$HASH_OUT\""
    echo "  (rockyou.txt may need to be installed; check /usr/share/wordlists.)"
fi
echo "  Inspect the capture with: sudo tshark -r \"$OUT\""
echo
echo "Notes:"
echo "  * wcn36xx is passive-only (no injection) and 2.4 GHz only."
echo "  * A handshake/PMKID requires client activity during capture."
echo "  * Cracking on this 4xCortex-A53 CPU is slow; use targeted wordlists."
echo "  * Exit status is 0 even when no handshake was found."

if [ "$STOP_RC" -ne 0 ]; then
    exit 1
fi
exit 0

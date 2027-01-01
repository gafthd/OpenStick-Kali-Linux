#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# wifi-scan.sh - 2.4 GHz access point survey for the wcn36xx radio.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"
NET_CTL="/usr/local/bin/net-ctl.sh"
if [ ! -x "$NET_CTL" ]; then
    NET_CTL="$(command -v net-ctl.sh 2>/dev/null || true)"
fi

usage() {
    cat <<'EOF'
wifi-scan.sh - survey nearby 2.4 GHz Wi-Fi access points

USAGE
  wifi-scan.sh [--iface wlan0] [--csv FILE] [--pause] [--help]

OPTIONS
  --iface IFACE   Wireless interface to scan with (default: wlan0)
  --csv FILE      Also write the results as CSV (header:
                  bssid,ssid,channel,signal,security). Overwrites FILE.
  --pause         Temporarily release the radio (net-ctl wifi off,
                  which reloads the wcn36xx driver), scan, and restore
                  the saved mode even on errors (EXIT/INT/TERM trap).
                  Only needed if a direct scan fails with EBUSY or the
                  radio is off.
  -h, --help      Show this help and exit

OUTPUT
  A table sorted strongest signal first:
    BSSID  SSID  CH  SIG(dBm)  SECURITY
  SSIDs that are empty are shown as <hidden>.
  Security is one of OPEN, WEP, WPA, WPA2, WPA3 or a comma-separated
  combination such as WPA2,WPA3.

EXAMPLES
  wifi-scan.sh
  wifi-scan.sh --pause
  wifi-scan.sh --pause --csv /home/user/tools/logs/survey.csv
  sudo wifi-scan.sh --iface wlan0 --pause

CAVEATS
  * The wcn36xx chip has one 2.4 GHz radio. On this image a direct scan
    usually works even while wlan0 is associated, keeping the uplink up.
    If another scan is in progress it can fail with EBUSY; wait a moment
    and retry, or use --pause.
  * --pause drops the Wi-Fi uplink (and any AP/ap+sta service) and
    reloads the wcn36xx driver, typically 10-30 seconds. The previous
    mode is restored automatically by a trap, including when the scan
    fails or is interrupted.
  * Only 2.4 GHz channels are surveyed; this radio has no 5 GHz band.

AUTHORIZATION
  Only scan wireless networks that you own or have explicit written
  permission to test. Passive scanning is still regulated in some
  jurisdictions.
EOF
}

die() {
    echo "wifi-scan.sh: $*" >&2
    exit 1
}

parse_args() {
    IFACE="wlan0"
    CSV=""
    PAUSE=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --iface)
                [ "$#" -ge 2 ] || die "--iface requires an interface name"
                IFACE="$2"
                shift 2
                ;;
            --iface=*)
                IFACE="${1#*=}"
                shift
                ;;
            --csv)
                [ "$#" -ge 2 ] || die "--csv requires a file path"
                CSV="$2"
                shift 2
                ;;
            --csv=*)
                CSV="${1#*=}"
                shift
                ;;
            --pause)
                PAUSE=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "wifi-scan.sh: unknown argument: $1" >&2
                echo "Try 'wifi-scan.sh --help' for usage." >&2
                exit 1
                ;;
        esac
    done
    [ -n "$IFACE" ] || die "--iface cannot be empty"
    if [ -n "$CSV" ]; then
        case "$CSV" in
            /*) ;;
            *) CSV="$PWD/$CSV" ;;
        esac
    fi
}

parse_args "$@"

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
need_cmd python3 "sudo apt-get update && sudo apt-get install -y python3"
if [ "$PAUSE" -eq 1 ]; then
    need_cmd ip "sudo apt-get update && sudo apt-get install -y iproute2"
    if [ -z "$NET_CTL" ] || [ ! -x "$NET_CTL" ]; then
        echo "Error: net-ctl.sh not found (expected /usr/local/bin/net-ctl.sh); --pause needs it." >&2
        exit 1
    fi
    if command -v flock >/dev/null 2>&1; then
        exec 8>"${TMPDIR:-/tmp}/wifi-scan-pause.lock"
        if ! flock -n 8; then
            echo "Error: another paused Wi-Fi scan is already running; wait for it to finish." >&2
            exit 1
        fi
    fi
fi

mkdir -p "$LOGS_DIR"
chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true

read_conf_value() {
    local key="$1" line val
    [ -r /etc/net-ctl.conf ] || return 0
    line="$(grep -m1 "^${key}=" /etc/net-ctl.conf 2>/dev/null || true)"
    [ -n "$line" ] || return 0
    val="${line#*=}"
    val="$(printf '%s\n' "$val" | sed -e "s/^'//" -e "s/'$//" -e 's/^"//' -e 's/"$//')"
    printf '%s' "$val"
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

RAW=""
ERR=""
SAVED_MODE=""
LIGHT_PAUSE=0
RESTORED=0
RESTORE_FAILED=0

restore_radio() {
    [ "$PAUSE" -eq 1 ] || return 0
    [ "$RESTORED" -eq 1 ] && return 0
    RESTORED=1
    if [ -z "$SAVED_MODE" ]; then
        echo "Warning: no saved WIFI_MODE was available; not restoring Wi-Fi automatically." >&2
        return 0
    fi
    if [ "$LIGHT_PAUSE" -eq 1 ]; then
        echo "Restoring Wi-Fi mode 'off' (re-blocking radio)..." >&2
        ip link set "$IFACE" down 2>/dev/null || true
        for rf in /sys/class/rfkill/rfkill*; do
            [ -f "$rf/type" ] || continue
            if [ "$(cat "$rf/type" 2>/dev/null || true)" = "wlan" ]; then
                printf '1\n' > "$rf/soft" 2>/dev/null || true
            fi
        done
        echo "Wi-Fi restored to 'off'." >&2
        return 0
    fi
    echo "Restoring Wi-Fi mode '$SAVED_MODE'..." >&2
    ip link set "$IFACE" down 2>/dev/null || true
    nmcli device set "$IFACE" managed yes >/dev/null 2>&1 || true
    unblock_wlan_rfkill
    RESTORE_OK=0
    for try in 1 2 3 4 5 6; do
        if "$NET_CTL" wifi "$SAVED_MODE"; then
            RESTORE_OK=1
            break
        fi
        echo "Restore attempt $try failed (net-ctl busy or driver busy); retrying..." >&2
        sleep 3
    done
    if [ "$RESTORE_OK" -eq 1 ]; then
        echo "Wi-Fi restored to '$SAVED_MODE'." >&2
    else
        RESTORE_FAILED=1
        echo "Warning: failed to restore Wi-Fi mode '$SAVED_MODE'." >&2
        echo "Restore manually with: sudo $NET_CTL wifi '$SAVED_MODE'" >&2
    fi
    return 0
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    # Once cleanup starts, let the Wi-Fi restore finish before exiting.
    trap '' INT TERM
    if [ "$PAUSE" -eq 1 ]; then
        restore_radio
    fi
    if [ -n "$RAW" ]; then rm -f -- "$RAW"; fi
    if [ -n "$ERR" ]; then rm -f -- "$ERR"; fi
    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

RAW="$(mktemp "${TMPDIR:-/tmp}/wifi-scan-raw.XXXXXX")"
ERR="$(mktemp "${TMPDIR:-/tmp}/wifi-scan-err.XXXXXX")"
SCAN_TIMEOUT="${SCAN_TIMEOUT:-20}"

if [ "$PAUSE" -eq 0 ]; then
    echo "Scanning $IFACE (passive 2.4 GHz survey)..." >&2
    SCAN_RC=0
    if command -v timeout >/dev/null 2>&1; then
        timeout "$SCAN_TIMEOUT" iw dev "$IFACE" scan >"$RAW" 2>"$ERR" || SCAN_RC=$?
    else
        iw dev "$IFACE" scan >"$RAW" 2>"$ERR" || SCAN_RC=$?
    fi
    if [ "$SCAN_RC" -ne 0 ]; then
        echo "Error: 'iw dev $IFACE scan' failed." >&2
        if [ -s "$ERR" ]; then sed 's/^/  iw: /' "$ERR" >&2; fi
        if grep -qi 'busy' "$ERR" 2>/dev/null; then
            echo "The wcn36xx radio is busy (EBUSY): another scan may be in progress." >&2
        fi
        echo "Wait a few seconds and retry, or re-run with --pause to release the radio," >&2
        echo "scan, and restore the saved Wi-Fi mode afterwards." >&2
        exit 1
    fi
    if ! grep -q '^BSS ' "$RAW"; then
        echo "Error: 'iw dev $IFACE scan' returned no access points (empty result)." >&2
        echo "On wcn36xx this usually means the radio is off or another scan is still running." >&2
        echo "Re-run with --pause to temporarily release the radio and restore the saved mode afterwards." >&2
        exit 1
    fi
else
    SAVED_MODE="$(read_conf_value WIFI_MODE || true)"
    if [ -n "$SAVED_MODE" ]; then
        echo "Paused scan: saved current Wi-Fi mode '$SAVED_MODE'." >&2
    else
        echo "Warning: could not read WIFI_MODE from /etc/net-ctl.conf; Wi-Fi will not be restored automatically." >&2
    fi
    # Prefer a lightweight release of the radio that does NOT reload the flaky
    # wcn36xx driver: for sta just disconnect the station and take the interface
    # away from NetworkManager; for off temporarily unblock rfkill. Only ap /
    # ap+sta need the full 'net-ctl wifi off' (hostapd + driver reload).
    case "$SAVED_MODE" in
        off)
            LIGHT_PAUSE=1
            echo "Radio is off; temporarily unblocking for scan (no driver reload)..." >&2
            unblock_wlan_rfkill
            ip link set "$IFACE" up 2>/dev/null || true
            ;;
        *)
            echo "Releasing the radio for scanning (net-ctl wifi off reloads wcn36xx)..." >&2
            OFF_OK=0
            for try in 1 2 3 4; do
                if "$NET_CTL" wifi off; then
                    OFF_OK=1
                    break
                fi
                echo "'$NET_CTL wifi off' failed (another net-ctl action running?); retrying..." >&2
                sleep 3
            done
            if [ "$OFF_OK" -ne 1 ]; then
                echo "Error: '$NET_CTL wifi off' failed." >&2
                exit 1
            fi
            ;;
    esac

    # Wait for the interface to exist AND answer 'iw dev info' twice in a row
    # before touching it, otherwise the scan can race a driver reload and fail.
    unblock_wlan_rfkill
    READY=0
    i=0
    while [ "$i" -lt 45 ]; do
        unblock_wlan_rfkill
        if [ -d "/sys/class/net/$IFACE" ] && ip link set "$IFACE" up 2>/dev/null; then
            if iw dev "$IFACE" info >/dev/null 2>&1; then
                sleep 1
                if [ -d "/sys/class/net/$IFACE" ] && iw dev "$IFACE" info >/dev/null 2>&1; then
                    READY=1
                    break
                fi
            fi
        fi
        sleep 1
        i=$((i + 1))
    done
    if [ "$READY" -ne 1 ]; then
        echo "Error: $IFACE did not become ready for scanning after turning Wi-Fi off." >&2
        exit 1
    fi
    sleep 1

    # A wedged wcn36xx scan can block forever; bound each attempt with timeout.
    SCAN_TIMEOUT="${SCAN_TIMEOUT:-20}"
    SCAN_RC=0
    attempt=1
    while [ "$attempt" -le 4 ]; do
        : >"$RAW"
        : >"$ERR"
        unblock_wlan_rfkill
        ip link set "$IFACE" up 2>/dev/null || true
        SCAN_RC=0
        if command -v timeout >/dev/null 2>&1; then
            timeout "$SCAN_TIMEOUT" iw dev "$IFACE" scan >"$RAW" 2>"$ERR" || SCAN_RC=$?
        else
            iw dev "$IFACE" scan >"$RAW" 2>"$ERR" || SCAN_RC=$?
        fi
        if [ "$SCAN_RC" -eq 0 ] && grep -q '^BSS ' "$RAW"; then
            break
        fi
        sleep 2
        attempt=$((attempt + 1))
    done

    # Restore before parsing/printing so the uplink comes back as soon as
    # possible; the trap above covers every earlier failure path. Ignore
    # INT/TERM while the restore is running so it is never cut short.
    trap '' INT TERM
    restore_radio
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [ "$SCAN_RC" -ne 0 ]; then
        echo "Error: scan failed on $IFACE." >&2
        if [ -s "$ERR" ]; then sed 's/^/  iw: /' "$ERR" >&2; fi
        exit 1
    fi
fi

python3 - "$RAW" "${CSV:-}" <<'PY'
import csv
import re
import sys

raw_path = sys.argv[1]
csv_path = sys.argv[2] if len(sys.argv) > 2 else ""

records = []
cur = None
ctx = None

with open(raw_path, "r", encoding="utf-8", errors="replace") as fh:
    for raw_line in fh:
        line = raw_line.rstrip("\r\n")
        m = re.match(r"^BSS\s+([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})\b", line)
        if m:
            if cur is not None:
                records.append(cur)
            cur = {
                "bssid": m.group(1).lower(),
                "ssid": "",
                "freq": None,
                "signal": None,
                "privacy": False,
                "rsn": False,
                "wpa": False,
                "rsn_auth": [],
            }
            ctx = None
            continue
        if cur is None:
            continue
        stripped = line.lstrip(" \t")
        indent = len(line) - len(stripped)
        if re.match(r"^SSID:", stripped):
            val = stripped[5:]
            if val.startswith(" "):
                val = val[1:]
            cur["ssid"] = val.rstrip("\x00")
            ctx = None
            continue
        if re.match(r"^freq:\s*", stripped):
            mm = re.match(r"^freq:\s*([0-9]+(?:\.[0-9]+)?)", stripped)
            if mm:
                cur["freq"] = float(mm.group(1))
            ctx = None
            continue
        if re.match(r"^signal:\s*", stripped):
            mm = re.match(r"^signal:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*dBm", stripped)
            if mm:
                cur["signal"] = float(mm.group(1))
            ctx = None
            continue
        if re.match(r"^capability:", stripped):
            if "Privacy" in stripped:
                cur["privacy"] = True
            ctx = None
            continue
        if indent <= 1:
            mm = re.match(r"^(RSN|WPA):\s*(.*)$", stripped)
            if mm:
                if mm.group(1) == "RSN":
                    cur["rsn"] = True
                    ctx = "RSN"
                else:
                    cur["wpa"] = True
                    ctx = "WPA"
                am = re.search(r"Authentication suites:\s*(.*)$", mm.group(2))
                if am:
                    tokens = [t for t in re.split(r"\s+", am.group(1).strip()) if t]
                    if ctx == "RSN":
                        cur["rsn_auth"].extend(tokens)
                continue
            if stripped and not stripped.startswith("*"):
                ctx = None
                continue
        if ctx == "RSN":
            am = re.search(r"Authentication suites:\s*(.*)$", stripped)
            if am:
                tokens = [t for t in re.split(r"\s+", am.group(1).strip()) if t]
                cur["rsn_auth"].extend(tokens)

if cur is not None:
    records.append(cur)


def channel_of(rec):
    f = rec["freq"]
    if f is None:
        return 0
    if 2400.0 <= f <= 2500.0:
        return int(round((f - 2407.0) / 5.0))
    if 4900.0 <= f <= 5900.0:
        return int(round((f - 5000.0) / 5.0))
    if 5925.0 <= f <= 7125.0:
        return int(round((f - 5950.0) / 5.0))
    return 0


def security_of(rec):
    auth = [t.upper() for t in rec["rsn_auth"]]
    sae = any("SAE" in t for t in auth)
    parts = []
    if rec["rsn"]:
        non_sae = [t for t in auth if "SAE" not in t]
        if non_sae or not auth:
            parts.append("WPA2")
        if sae:
            parts.append("WPA3")
    if rec["wpa"]:
        parts.append("WPA")
    if parts:
        return ",".join(parts)
    if rec["privacy"]:
        return "WEP"
    return "OPEN"


rows = []
for rec in records:
    ssid = rec["ssid"]
    if not ssid.strip():
        ssid = "<hidden>"
    ch = channel_of(rec)
    sig = rec["signal"]
    sig_str = f"{sig:.0f}" if sig is not None else ""
    sec = security_of(rec)
    rows.append({
        "bssid": rec["bssid"],
        "ssid": ssid,
        "channel": ch,
        "signal": sig,
        "signal_str": sig_str,
        "security": sec,
    })

rows.sort(key=lambda r: (
    -(r["signal"] if r["signal"] is not None else -999.0),
    r["bssid"],
))

# Table columns: BSSID SSID CH SIG(dBm) SECURITY
table_rows = []
for r in rows:
    ssid_disp = r["ssid"]
    if len(ssid_disp) > 32:
        ssid_disp = ssid_disp[:29] + "..."
    table_rows.append([
        r["bssid"],
        ssid_disp,
        str(r["channel"]) if r["channel"] else "?",
        r["signal_str"] if r["signal_str"] else "?",
        r["security"],
    ])

headers = ["BSSID", "SSID", "CH", "SIG(dBm)", "SECURITY"]
widths = [len(h) for h in headers]
for tr in table_rows:
    for i, val in enumerate(tr):
        if len(val) > widths[i]:
            widths[i] = len(val)


def fmt_row(cells):
    return "  ".join(
        cells[i].ljust(widths[i]) if i < len(cells) - 1 else cells[i]
        for i in range(len(cells))
    )

print(fmt_row(headers).rstrip())
for tr in table_rows:
    print(fmt_row(tr).rstrip())
print()
print(f"Found {len(rows)} access point(s).")

if csv_path:
    try:
        with open(csv_path, "w", newline="", encoding="utf-8") as fh:
            writer = csv.writer(fh)
            writer.writerow(["bssid", "ssid", "channel", "signal", "security"])
            for r in rows:
                writer.writerow([
                    r["bssid"],
                    r["ssid"],
                    r["channel"] if r["channel"] else "",
                    r["signal_str"],
                    r["security"],
                ])
    except OSError as exc:
        print(f"Error: could not write CSV '{csv_path}': {exc}", file=sys.stderr)
        sys.exit(1)
    print(f"CSV written to: {csv_path}")
PY

if [ -n "$CSV" ] && [ -f "$CSV" ]; then
    chown "$REAL_USER": "$CSV" 2>/dev/null || true
fi
chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true

if [ "$RESTORE_FAILED" -eq 1 ]; then
    echo "Scan finished, but Wi-Fi restoration failed; see warning above." >&2
    exit 1
fi

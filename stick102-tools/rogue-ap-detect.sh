#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# rogue-ap-detect.sh - baseline/compare Wi-Fi environment and alert on evil-twin indicators.

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOGS_DIR="$TOOLS_DIR/logs"
BASELINE="$LOGS_DIR/rogue-baseline.tsv"
ALERT_LOG="$LOGS_DIR/rogue-alerts.log"
WIFI_SCAN="$TOOLS_DIR/wifi-scan.sh"
REAL_USER="${SUDO_USER:-${USER:-$(id -un)}}"

usage() {
    cat <<'EOF'
rogue-ap-detect.sh - baseline and monitor nearby Wi-Fi for evil-twin clues

USAGE
  rogue-ap-detect.sh baseline [--csv FILE]
  rogue-ap-detect.sh check
  rogue-ap-detect.sh watch [seconds]
  rogue-ap-detect.sh show
  rogue-ap-detect.sh --help

COMMANDS
  baseline [--csv FILE]
      Scan with "wifi-scan.sh" and save the observed BSSIDs
      (bssid, ssid, channel, security) to logs/rogue-baseline.tsv,
      sorted by BSSID. Overwrites an existing baseline and says so.
      With --csv FILE, also keep the raw scan CSV at FILE.
  check
      Scan again, compare against the baseline, print a human-readable
      report, and append all ALERT lines (timestamped) to
      logs/rogue-alerts.log. Exit status is 0 even when alerts are
      found; non-zero only for setup/scan errors.
  watch [seconds]
      Repeat check every N seconds (default 60) until Ctrl-C. Alerts
      are appended to the alert log.
  show
      Print the stored baseline.
  -h, --help
      Show this help and exit.

ALERT TYPES
  * New BSSID not present in the baseline (especially if it uses a
    known SSID).
  * Same SSID seen on multiple BSSIDs in the current scan (possible
    evil twin / rogue AP).
  * Known BSSID changed channel.
  * Known BSSID security changed/downgraded (OPEN/WEP or fewer
    security types than before; compare sets of WPA2,WPA3,WPA,...).
  * Unknown OPEN/WEP networks are listed as INFO.

EXAMPLES
  rogue-ap-detect.sh baseline
  rogue-ap-detect.sh baseline --csv /home/user/tools/logs/baseline-scan.csv
  rogue-ap-detect.sh check
  rogue-ap-detect.sh watch 120
  rogue-ap-detect.sh show

CAVEATS
  * Scans normally run directly while the STA uplink stays up. If the
    radio is busy (EBUSY) or Wi-Fi is off/AP mode, the script falls back
    to "wifi-scan.sh --pause", which reloads the radio and restores the
    previous net-ctl mode (uplink drops for roughly 10-30 seconds).
  * Do not wrap long scans in an external "timeout" command: let the
    script finish or press Ctrl-C so the radio is restored cleanly.
  * Alerts are heuristics: legitimate new APs, mesh nodes, channel
    changes or dual-band SSIDs can trigger them. Verify before acting.
  * Take the baseline from a trusted environment.
  * No frames are injected; the scan is passive, 2.4 GHz only.

AUTHORIZATION
  Only scan networks you own or have explicit written authorization to
  test. Monitoring radio spectrum is regulated in some jurisdictions.
EOF
}

die() {
    echo "rogue-ap-detect.sh: $*" >&2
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

chown_if_root() {
    local f="$1"
    if [ "$(id -u)" -eq 0 ] && [ -e "$f" ]; then
        chown "$REAL_USER": "$f" 2>/dev/null || true
    fi
}

ensure_logs() {
    mkdir -p "$LOGS_DIR"
    if [ "$(id -u)" -eq 0 ]; then
        chown "$REAL_USER": "$LOGS_DIR" 2>/dev/null || true
    fi
    if [ ! -w "$LOGS_DIR" ]; then
        echo "Error: log directory is not writable: $LOGS_DIR" >&2
        echo "Fix ownership/permissions (e.g. sudo chown -R $REAL_USER: $TOOLS_DIR/logs)." >&2
        exit 1
    fi
}

ensure_logs

RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rogue-ap.XXXXXX")"
CSV_TMP="$RUN_DIR/scan.csv"
SCAN_CSV="$CSV_TMP"
cleanup() {
    rm -rf -- "$RUN_DIR" 2>/dev/null || true
}
trap cleanup EXIT

run_scan() {
    local csv_dest="${1:-$CSV_TMP}"
    SCAN_CSV="$csv_dest"
    if [ ! -f "$WIFI_SCAN" ]; then
        echo "Error: wifi-scan.sh not found: $WIFI_SCAN" >&2
        echo "Put wifi-scan.sh next to rogue-ap-detect.sh in $TOOLS_DIR." >&2
        return 1
    fi
    if [ ! -x "$WIFI_SCAN" ]; then
        echo "Error: wifi-scan.sh is not executable: $WIFI_SCAN" >&2
        echo "Fix with: chmod +x \"$WIFI_SCAN\"" >&2
        return 1
    fi
    if [ ! -d "$(dirname "$csv_dest")" ]; then
        echo "Error: CSV output directory does not exist: $(dirname "$csv_dest")" >&2
        return 1
    fi
    echo "Running Wi-Fi scan..." >&2
    local attempt
    for attempt in 1 2 3; do
        rm -f -- "$csv_dest" "$RUN_DIR/scan.out" "$RUN_DIR/scan.err"
        if "$WIFI_SCAN" --csv "$csv_dest" >"$RUN_DIR/scan.out" 2>"$RUN_DIR/scan.err" \
            && [ -s "$csv_dest" ]; then
            return 0
        fi
        [ "$attempt" -lt 3 ] && sleep 3
    done
    rm -f -- "$csv_dest" "$RUN_DIR/scan.out" "$RUN_DIR/scan.err"
    echo "Direct scan failed; retrying with paused scan (uplink may drop briefly)..." >&2
    if "$WIFI_SCAN" --pause --csv "$csv_dest" >"$RUN_DIR/scan.out" 2>"$RUN_DIR/scan.err" \
        && [ -s "$csv_dest" ]; then
        return 0
    fi
    echo "Error: wifi-scan.sh failed." >&2
    if [ -s "$RUN_DIR/scan.out" ]; then sed 's/^/  scan: /' "$RUN_DIR/scan.out" >&2; fi
    if [ -s "$RUN_DIR/scan.err" ]; then sed 's/^/  scan: /' "$RUN_DIR/scan.err" >&2; fi
    return 1
}

py_rogue() {
    python3 - "$@" <<'PY'
import csv
import os
import sys
from datetime import datetime


def die(msg):
    print(f"Error: {msg}", file=sys.stderr)
    sys.exit(1)


def now_iso():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def clean_tsv(value):
    return str(value).replace("\t", " ").replace("\r", " ").replace("\n", " ")


def read_scan(path):
    try:
        fh = open(path, "r", newline="", encoding="utf-8", errors="replace")
    except OSError as exc:
        die(f"cannot read scan CSV '{path}': {exc}")
    with fh:
        reader = csv.DictReader(fh)
        if not reader.fieldnames:
            die(f"scan CSV '{path}' has no header")
        required = {"bssid", "ssid", "channel", "signal", "security"}
        missing = required - set(reader.fieldnames)
        if missing:
            die(f"scan CSV '{path}' is missing columns: {', '.join(sorted(missing))}")
        rows = []
        for row in reader:
            bssid = (row.get("bssid") or "").strip().lower()
            if not bssid:
                continue
            ssid = row.get("ssid") or ""
            if ssid == "":
                ssid = "<hidden>"
            channel = (row.get("channel") or "").strip()
            signal = (row.get("signal") or "").strip()
            security = (row.get("security") or "").strip().upper() or "OPEN"
            rows.append({
                "bssid": bssid,
                "ssid": ssid,
                "channel": channel,
                "signal": signal,
                "security": security,
            })
        return rows


def read_baseline(path):
    if not os.path.isfile(path):
        die(f"baseline not found: {path} (run: rogue-ap-detect.sh baseline)")
    entries = {}
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for lineno, line in enumerate(fh, 1):
                line = line.rstrip("\n")
                if not line.strip() or line.startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) != 4:
                    die(f"malformed baseline line {lineno} in {path}: expected 4 tab-separated fields")
                bssid, ssid, channel, security = parts
                bssid = bssid.strip().lower()
                entries[bssid] = {
                    "bssid": bssid,
                    "ssid": ssid,
                    "channel": channel.strip(),
                    "security": security.strip().upper() or "OPEN",
                }
    except OSError as exc:
        die(f"cannot read baseline '{path}': {exc}")
    return entries


def parse_signal(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return -999.0


def mode_to_baseline(csv_path, baseline_path):
    rows = read_scan(csv_path)
    lines = []
    for row in sorted(rows, key=lambda r: (r["bssid"], r["ssid"])):
        lines.append("\t".join([
            clean_tsv(row["bssid"]),
            clean_tsv(row["ssid"]),
            clean_tsv(row["channel"]),
            clean_tsv(row["security"]),
        ]))
    tmp_path = baseline_path + ".tmp"
    try:
        with open(tmp_path, "w", encoding="utf-8", newline="\n") as fh:
            if lines:
                fh.write("\n".join(lines) + "\n")
        os.replace(tmp_path, baseline_path)
    except OSError as exc:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        die(f"cannot write baseline '{baseline_path}': {exc}")
    try:
        os.chmod(baseline_path, 0o644)
    except OSError:
        pass
    print(f"Baseline saved: {len(lines)} BSSID(s) -> {baseline_path}")
    return 0


def mode_compare(csv_path, baseline_path, alert_log):
    base = read_baseline(baseline_path)
    rows = read_scan(csv_path)

    # Deduplicate by BSSID, keeping the strongest signal if duplicated.
    current = {}
    for row in rows:
        bssid = row["bssid"]
        if bssid not in current or parse_signal(row["signal"]) > parse_signal(current[bssid]["signal"]):
            current[bssid] = row

    base_ssids = {}
    for bssid, entry in base.items():
        base_ssids.setdefault(entry["ssid"], set()).add(bssid)

    current_ssids = {}
    for bssid, entry in current.items():
        current_ssids.setdefault(entry["ssid"], set()).add(bssid)

    alerts = []
    infos = []

    # 1) New BSSIDs not present in baseline.
    for bssid in sorted(current):
        cur = current[bssid]
        if bssid in base:
            continue
        sec_set = {s for s in cur["security"].split(",") if s}
        sig_txt = cur["signal"] if cur["signal"] else "?"
        if cur["ssid"] in base_ssids:
            alerts.append(
                f"New BSSID {bssid} advertising known SSID {cur['ssid']!r} "
                f"(ch {cur['channel'] or '?'}, signal {sig_txt} dBm, security {cur['security']}) "
                f"- possible evil twin"
            )
        else:
            alerts.append(
                f"New BSSID {bssid} with unfamiliar SSID {cur['ssid']!r} "
                f"(ch {cur['channel'] or '?'}, signal {sig_txt} dBm, security {cur['security']})"
            )
        if "OPEN" in sec_set or "WEP" in sec_set:
            infos.append(
                f"Unknown OPEN/WEP network: BSSID {bssid} SSID {cur['ssid']!r} "
                f"(ch {cur['channel'] or '?'}, security {cur['security']})"
            )

    # 2) Same SSID advertised by multiple BSSIDs in the current scan.
    for ssid in sorted(current_ssids):
        if ssid == "<hidden>":
            continue
        bssids = sorted(current_ssids[ssid])
        if len(bssids) > 1:
            desc = ", ".join(
                f"{b} (ch {current[b]['channel'] or '?'}, {current[b]['security']})"
                for b in bssids
            )
            alerts.append(
                f"SSID {ssid!r} seen on {len(bssids)} BSSIDs: {desc} - possible evil twin"
            )

    # 3) Known BSSIDs: channel changes and security changes/downgrades.
    for bssid in sorted(set(base) & set(current)):
        old = base[bssid]
        new = current[bssid]
        if old["channel"] != new["channel"]:
            alerts.append(
                f"Known BSSID {bssid} ({old['ssid']!r}) changed channel "
                f"{old['channel'] or '?'} -> {new['channel'] or '?'}"
            )
        old_set = {s for s in old["security"].split(",") if s}
        new_set = {s for s in new["security"].split(",") if s}
        if old_set != new_set:
            downgraded = ("OPEN" in new_set or "WEP" in new_set) or (not old_set.issubset(new_set))
            if downgraded:
                alerts.append(
                    f"Known BSSID {bssid} ({old['ssid']!r}) security changed/downgraded "
                    f"{old['security']} -> {new['security']}"
                )
            else:
                infos.append(
                    f"Known BSSID {bssid} ({old['ssid']!r}) security changed "
                    f"{old['security']} -> {new['security']} (additional security)"
                )

    # 4) Baseline BSSIDs not seen this time (info only).
    missing = sorted(set(base) - set(current))
    if missing:
        shown = ", ".join(f"{b} ({base[b]['ssid']!r})" for b in missing[:10])
        more = "" if len(missing) <= 10 else f" ... (+{len(missing) - 10} more)"
        infos.append(f"{len(missing)} baseline BSSID(s) not seen in this scan: {shown}{more}")

    ts = now_iso()
    print(f"=== Rogue AP check @ {ts} ===")
    print(f"Baseline BSSIDs : {len(base)}")
    print(f"Observed BSSIDs : {len(current)}")
    print(f"Alerts          : {len(alerts)}")
    print(f"Info            : {len(infos)}")
    if alerts:
        print()
        print("Alerts:")
        for alert in alerts:
            print(f"  [ALERT] {alert}")
    else:
        print()
        print("No evil-twin indicators detected.")
    if infos:
        print()
        print("Info:")
        for info in infos:
            print(f"  [INFO] {info}")

    if alerts:
        try:
            with open(alert_log, "a", encoding="utf-8", newline="\n") as fh:
                for alert in alerts:
                    fh.write(f"{ts} ALERT {alert}\n")
        except OSError as exc:
            print(f"Warning: could not append alerts to '{alert_log}': {exc}", file=sys.stderr)
        else:
            try:
                os.chmod(alert_log, 0o600)
            except OSError:
                pass
            print()
            print(f"Appended {len(alerts)} alert(s) to {alert_log}")
    else:
        print(f"Alert log: {alert_log} (nothing appended)")
    return 0


def mode_show(baseline_path):
    base = read_baseline(baseline_path)
    if not base:
        print(f"Baseline is empty: {baseline_path}")
        return 0
    headers = ["BSSID", "SSID", "CH", "SECURITY"]
    rows = []
    for bssid in sorted(base):
        e = base[bssid]
        rows.append([e["bssid"], e["ssid"], e["channel"] or "?", e["security"]])
    widths = [len(h) for h in headers]
    for r in rows:
        for i, val in enumerate(r):
            widths[i] = max(widths[i], len(val))

    def fmt(cells):
        return "  ".join(
            cells[i].ljust(widths[i]) if i < len(cells) - 1 else cells[i]
            for i in range(len(cells))
        )

    print(f"Baseline: {len(rows)} BSSID(s) from {baseline_path}")
    print(fmt(headers).rstrip())
    for r in rows:
        print(fmt(r).rstrip())
    return 0


def main():
    mode = sys.argv[1]
    if mode == "to_baseline":
        return mode_to_baseline(sys.argv[2], sys.argv[3])
    if mode == "compare":
        return mode_compare(sys.argv[2], sys.argv[3], sys.argv[4])
    if mode == "show":
        return mode_show(sys.argv[2])
    die(f"unknown helper mode: {mode}")


if __name__ == "__main__":
    sys.exit(main())
PY
}

cmd_baseline() {
    local csv_save=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --csv)
                [ "$#" -ge 2 ] || die "--csv requires a file path"
                csv_save="$2"
                shift 2
                ;;
            --csv=*)
                csv_save="${1#*=}"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "rogue-ap-detect.sh: unknown argument to baseline: $1" >&2
                exit 1
                ;;
        esac
    done
    if [ -n "$csv_save" ]; then
        case "$csv_save" in
            /*) ;;
            *) csv_save="$PWD/$csv_save" ;;
        esac
        [ -d "$(dirname "$csv_save")" ] || die "CSV output directory does not exist: $(dirname "$csv_save")"
    fi
    if [ -f "$BASELINE" ]; then
        echo "Overwriting existing baseline: $BASELINE"
    fi
    if [ -n "$csv_save" ]; then
        if ! run_scan "$csv_save"; then
            return 1
        fi
        echo "Raw scan CSV saved to: $csv_save"
    else
        if ! run_scan "$CSV_TMP"; then
            return 1
        fi
    fi
    if ! py_rogue to_baseline "$SCAN_CSV" "$BASELINE"; then
        return 1
    fi
    chown_if_root "$BASELINE"
    chown_if_root "$SCAN_CSV"
    return 0
}

cmd_check() {
    if [ "$#" -gt 0 ]; then
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "rogue-ap-detect.sh: check takes no arguments" >&2
                exit 1
                ;;
        esac
    fi
    if [ ! -f "$BASELINE" ]; then
        echo "Error: baseline not found: $BASELINE" >&2
        echo "Run 'rogue-ap-detect.sh baseline' first." >&2
        return 1
    fi
    if ! run_scan "$CSV_TMP"; then
        return 1
    fi
    if ! py_rogue compare "$SCAN_CSV" "$BASELINE" "$ALERT_LOG"; then
        return 1
    fi
    chown_if_root "$ALERT_LOG"
    return 0
}

cmd_watch() {
    local interval="60"
    if [ "$#" -gt 1 ]; then
        die "watch takes at most one argument: watch [seconds]"
    fi
    if [ "$#" -eq 1 ]; then
        interval="$1"
    fi
    if ! [[ "$interval" =~ ^[1-9][0-9]*$ ]]; then
        die "watch interval must be a positive integer number of seconds"
    fi
    if [ ! -f "$BASELINE" ]; then
        echo "Error: baseline not found: $BASELINE" >&2
        echo "Run 'rogue-ap-detect.sh baseline' first." >&2
        return 1
    fi
    echo "Watching every ${interval}s (Ctrl-C stops). Each scan pauses the STA uplink briefly."
    trap 'echo; echo "Watch stopped."; exit 0' INT
    trap 'exit 143' TERM
    local n=0
    while :; do
        n=$((n + 1))
        echo
        echo "===== watch #$n @ $(date -Is) ====="
        if run_scan "$CSV_TMP"; then
            if ! py_rogue compare "$SCAN_CSV" "$BASELINE" "$ALERT_LOG"; then
                echo "Warning: comparison failed for this scan." >&2
            fi
            chown_if_root "$ALERT_LOG"
        else
            echo "Warning: scan failed in this iteration; retrying after ${interval}s." >&2
        fi
        sleep "$interval"
    done
}

cmd_show() {
    if [ "$#" -gt 0 ]; then
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "rogue-ap-detect.sh: show takes no arguments" >&2
                exit 1
                ;;
        esac
    fi
    if [ ! -f "$BASELINE" ]; then
        echo "Error: baseline not found: $BASELINE" >&2
        echo "Run 'rogue-ap-detect.sh baseline' first." >&2
        return 1
    fi
    py_rogue show "$BASELINE"
}

SUBCMD="$1"
shift

case "$SUBCMD" in
    baseline)
        cmd_baseline "$@"
        ;;
    check)
        cmd_check "$@"
        ;;
    watch)
        cmd_watch "$@"
        ;;
    show)
        cmd_show "$@"
        ;;
    -h|--help|help)
        usage
        exit 0
        ;;
    *)
        echo "rogue-ap-detect.sh: unknown command: $SUBCMD" >&2
        usage >&2
        exit 1
        ;;
esac

#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6 || true)"

section() {
    printf '\n=== %s ===\n' "$1"
}

priv() {
    sudo -n "$@" 2>/dev/null || true
}

is_alive() {
    local pid="${1:-}" state=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -d "/proc/$pid" ]] || return 1
    state="$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $1}' || true)"
    [[ -n "$state" && "$state" != "Z" ]]
}

show_state_file() {
    local label="$1" file="$2" content=""
    if [[ -f "$file" ]]; then
        content="$(head -c 300 "$file" 2>/dev/null | tr '\n' ' ' || true)"
        printf '  %-22s present: %s\n' "$label" "${content:-(empty)}"
    else
        printf '  %-22s absent\n' "$label"
    fi
}

show_pid_file() {
    local label="$1" file="$2" pid=""
    if [[ ! -f "$file" ]]; then
        printf '  %-22s stopped (no pid file)\n' "$label"
        return 0
    fi
    pid="$(tr -d '[:space:]' < "$file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && is_alive "$pid"; then
        printf '  %-22s running (pid %s)\n' "$label" "$pid"
    elif [[ -n "$pid" ]]; then
        printf '  %-22s stale pid file (pid %s not running)\n' "$label" "$pid"
    else
        printf '  %-22s stale/empty pid file\n' "$label"
    fi
}

print_category() {
    local name="$1"
    shift
    local -a have=() miss=()
    local cmd
    for cmd in "$@"; do
        if command -v "$cmd" >/dev/null 2>&1; then
            have+=("$cmd")
        else
            miss+=("$cmd")
        fi
    done
    local total=$(( ${#have[@]} + ${#miss[@]} ))
    local have_s="" miss_s=""
    if (( ${#have[@]} )); then have_s="${have[*]}"; fi
    if (( ${#miss[@]} )); then miss_s="${miss[*]}"; fi
    printf '  %-8s installed %d/%d: %s\n' "$name" "${#have[@]}" "$total" "${have_s:--}"
    if [[ -n "$miss_s" ]]; then
        printf '  %-8s missing      : %s\n' "" "$miss_s"
    fi
}

# ---------------------------------------------------------------------------
section "Device"
runtime_host="$(hostname 2>/dev/null || true)"
file_host="$(tr -d '[:space:]' < /etc/hostname 2>/dev/null || true)"
printf 'Hostname (runtime)   : %s\n' "${runtime_host:-unknown}"
printf 'Hostname (/etc)      : %s\n' "${file_host:-unknown}"
HOST_MISMATCH=0
if [[ -n "$runtime_host" && -n "$file_host" && "$runtime_host" != "$file_host" ]]; then
    printf '  [WARN] hostname mismatch: runtime="%s" /etc/hostname="%s"\n' "$runtime_host" "$file_host"
    HOST_MISMATCH=1
fi
host_in_hosts=0
if [[ -n "$runtime_host" ]] && grep -qw -- "$runtime_host" /etc/hosts 2>/dev/null; then
    host_in_hosts=1
fi
if (( ! host_in_hosts )); then
    printf '  [WARN] /etc/hosts has no entry for runtime hostname "%s" (sudo may warn "unable to resolve host")\n' "${runtime_host:-unknown}"
    HOST_MISMATCH=1
fi

model=""
for mf in /sys/firmware/devicetree/base/model /proc/device-tree/model; do
    if [[ -r "$mf" ]]; then
        model="$(tr -d '\0' < "$mf" 2>/dev/null || true)"
        if [[ -n "$model" ]]; then
            break
        fi
    fi
done
if [[ -z "$model" ]]; then
    model="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
fi
printf 'Model                : %s\n' "${model:-unknown}"
printf 'Kernel               : %s\n' "$(uname -r 2>/dev/null || echo unknown)"
os_pretty="$(awk -F= '/^PRETTY_NAME=/{sub(/^"/,"",$2); sub(/"$/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true)"
printf 'OS                   : %s\n' "${os_pretty:-unknown}"
printf 'Uptime               : %s\n' "$(uptime -p 2>/dev/null || uptime 2>/dev/null || echo unknown)"
printf 'Load average         : %s\n' "$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null || echo unknown)"

printf 'Memory (free -m):\n'
free -m 2>/dev/null | sed 's/^/  /' || echo "  unavailable"

printf 'Swap / zram:\n'
if [[ -r /proc/swaps ]]; then
    awk 'NR==1 {print "  "$0; n=1} NR>1 {print "  "$0} END {if (!n) print "  (no active swap)"}' /proc/swaps 2>/dev/null || true
else
    echo "  (/proc/swaps unreadable)"
fi
for zdev in /sys/block/zram*; do
    [[ -d "$zdev" ]] || continue
    zsize="$(cat "$zdev/disksize" 2>/dev/null || true)"
    if [[ "$zsize" =~ ^[0-9]+$ ]]; then
        printf '  %s disksize: %d MiB\n' "$(basename "$zdev")" "$(( zsize / 1024 / 1024 ))"
    fi
done
if command -v zramctl >/dev/null 2>&1; then
    zout="$(zramctl 2>/dev/null || true)"
    if [[ -n "$zout" ]]; then
        printf '%s\n' "$zout" | sed 's/^/  /'
    fi
fi

printf 'Disk (/):\n'
df -h / 2>/dev/null | sed 's/^/  /' || echo "  unavailable"

# ---------------------------------------------------------------------------
section "Network"
printf 'IPv4 addresses (ip -4 -br addr):\n'
ip -4 -br addr 2>/dev/null | sed 's/^/  /' || echo "  unavailable"
printf 'Default route:\n'
def_route="$(ip -4 route show default 2>/dev/null || true)"
if [[ -n "$def_route" ]]; then
    printf '%s\n' "$def_route" | sed 's/^/  /'
else
    echo "  (none)"
fi

NETCTL_OUT=""
NETCTL_MODE=""
printf 'net-ctl status:\n'
if command -v net-ctl.sh >/dev/null 2>&1; then
    NETCTL_OUT="$(timeout 15 net-ctl.sh status 2>&1 | sed '/unable to resolve host/d' || true)"
    if [[ -n "$NETCTL_OUT" ]]; then
        printf '%s\n' "$NETCTL_OUT" | sed 's/^/  /'
    else
        echo "  (no output or timed out)"
    fi
    NETCTL_MODE="$(printf '%s\n' "$NETCTL_OUT" | sed -n 's/^Wi-Fi mode[[:space:]]*:[[:space:]]*//p' | awk '{print $1; exit}' || true)"
else
    echo "  net-ctl.sh not found"
fi

printf 'Wi-Fi link (wlan0):\n'
if command -v iw >/dev/null 2>&1; then
    iw_link="$(sudo -n iw dev wlan0 link 2>/dev/null || true)"
    if [[ -z "$iw_link" ]]; then
        echo "  (no output; wlan0 down or unavailable)"
    elif grep -q 'Not connected' <<<"$iw_link"; then
        echo "  not connected"
    else
        ssid="$(printf '%s\n' "$iw_link" | awk '/^[ \t]*SSID:/{sub(/^[ \t]*SSID:[ \t]*/,""); print; exit}')"
        sig="$(printf '%s\n' "$iw_link" | awk '/^[ \t]*signal:/{sub(/^[ \t]*signal:[ \t]*/,""); print; exit}')"
        bssid="$(printf '%s\n' "$iw_link" | awk '/^[ \t]*Connected to/{print $3; exit}')"
        printf '  associated: SSID=%s signal=%s\n' "${ssid:-?}" "${sig:-?}"
        if [[ -n "$bssid" ]]; then
            printf '  bssid: %s\n' "$bssid"
        fi
    fi
else
    echo "  iw not installed (see net-ctl status above for Wi-Fi mode)"
fi

wifi_is_ap=0
case "${NETCTL_MODE:-}" in
    ap|ap+sta) wifi_is_ap=1 ;;
esac
if (( ! wifi_is_ap )) && command -v pgrep >/dev/null 2>&1; then
    if pgrep -x hostapd >/dev/null 2>&1; then
        wifi_is_ap=1
    fi
fi
if (( wifi_is_ap )); then
    printf 'hostapd log: /run/net-ctl/hostapd.log\n'
    if sudo -n test -f /run/net-ctl/hostapd.log 2>/dev/null; then
        hsize="$(sudo -n stat -c %s /run/net-ctl/hostapd.log 2>/dev/null || echo "?")"
        printf '  present (%s bytes)\n' "$hsize"
    else
        echo "  (not present or unreadable)"
    fi
fi

printf 'USB gadget (/sys/kernel/config/usb_gadget):\n'
GADGET_ROOT=/sys/kernel/config/usb_gadget
if [[ -d "$GADGET_ROOT" ]]; then
    gadget_found=0
    for gd in "$GADGET_ROOT"/*; do
        [[ -d "$gd" ]] || continue
        gadget_found=1
        gname="$(basename "$gd")"
        udc="$(cat "$gd/UDC" 2>/dev/null || true)"
        funcs=""
        for fn in "$gd"/functions/*; do
            [[ -e "$fn" || -L "$fn" ]] || continue
            fname="$(basename "$fn")"
            funcs="${funcs:+$funcs, }$fname"
        done
        printf '  %s: UDC=%s functions=%s\n' "$gname" "${udc:-unbound}" "${funcs:-none}"
    done
    (( gadget_found )) || echo "  (none)"
else
    echo "  (configfs gadget path not present)"
fi
printf 'Loaded usb_f modules (lsmod):\n'
lsmod_out="$(lsmod 2>/dev/null | awk '$1 ~ /^usb_f/ {print}' || true)"
if [[ -n "$lsmod_out" ]]; then
    printf '  %s\n' "Module Size Used by"
    printf '%s\n' "$lsmod_out" | sed 's/^/  /'
else
    echo "  (none or lsmod unavailable)"
fi

# ---------------------------------------------------------------------------
section "Toolkit"
print_category scan nmap masscan hping3
print_category sniff tcpdump tshark ngrep tcpflow iftop nethogs dsniff ettercap responder
print_category web sqlmap ffuf gobuster nikto whatweb dirb wpscan commix dalfox feroxbuster nuclei searchsploit
print_category creds hydra john ncrack
print_category ad nxc netexec smbclient enum4linux-ng snmpwalk onesixtyone ldapdomaindump kinit dig impacket-smbserver certipy bloodhound-python
print_category net nc socat proxychains4 tor ssh autossh arp-scan macchanger ike-scan
print_category wifi aircrack-ng hcxpcapngtool hcxdumptool reaver wifite
print_category lab inetsim yara fls mitmproxy
print_category blue arpwatch cowrie
print_category tools awg awg-quick gt curl wget python3 zsh

printf 'Python: %s\n' "$(python3 --version 2>&1 || echo "not found")"
pip_ver="$(python3 -m pip --version 2>&1 | head -n1 || true)"
printf 'pip   : %s\n' "${pip_ver:-not available}"

printf 'Tools directory: %s\n' "$TOOLS_DIR"
shopt -s nullglob
tool_scripts=("$TOOLS_DIR"/*.sh)
shopt -u nullglob
if (( ${#tool_scripts[@]} )); then
    printf '  shell helpers (%d):\n' "${#tool_scripts[@]}"
    for sf in "${tool_scripts[@]}"; do
        printf '    %s\n' "$(basename "$sf")"
    done
else
    echo "  (no *.sh files found)"
fi

# ---------------------------------------------------------------------------
section "Helpers state"
printf 'Log directory: %s\n' "$LOG_DIR"
if [[ -d "$LOG_DIR" ]]; then
    du -sh "$LOG_DIR" 2>/dev/null | awk '{print "  size: "$1}' || true
else
    echo "  (not created yet)"
fi
show_state_file "capture.state" "$LOG_DIR/capture.state"
show_state_file "monitor-state" "$LOG_DIR/monitor-state"
show_pid_file "fake-inet" "$LOG_DIR/fake-inet.pid"
show_pid_file "portal" "$LOG_DIR/portal.pid"
show_pid_file "honeypot" "$LOG_DIR/honeypot.pid"

if [[ -f "$LOG_DIR/rogue-baseline.tsv" ]]; then
    rb_lines="$(wc -l < "$LOG_DIR/rogue-baseline.tsv" 2>/dev/null || echo "?")"
    rb_bytes="$(wc -c < "$LOG_DIR/rogue-baseline.tsv" 2>/dev/null || echo "?")"
    printf '  %-22s present (%s lines, %s bytes)\n' "rogue-baseline.tsv" "$rb_lines" "$rb_bytes"
else
    printf '  %-22s absent\n' "rogue-baseline.tsv"
fi

if command -v systemctl >/dev/null 2>&1; then
    unit_state="$(timeout 5 systemctl is-active stick-reverse-tunnel 2>/dev/null || true)"
else
    unit_state="systemctl missing"
fi
printf '  %-22s %s\n' "stick-reverse-tunnel" "${unit_state:-unknown}"

# ---------------------------------------------------------------------------
section "Security notes"
root_status="$(sudo -n passwd -S root 2>/dev/null | awk '{print $2}' || true)"
case "$root_status" in
    P)  root_desc="P (password is set)" ;;
    L)  root_desc="L (locked)" ;;
    NP) root_desc="NP (NO password / empty root password)" ;;
    *)  root_desc="unknown (could not read via sudo -n passwd -S root)" ;;
esac
printf '  root password status    : %s\n' "$root_desc"
if [[ "$root_status" == "NP" ]]; then
    printf '    [WARN] root has an empty password; set one before field use.\n'
fi

nopass_files="$(sudo -n grep -Rls 'NOPASSWD' /etc/sudoers /etc/sudoers.d 2>/dev/null | tr '\n' ' ' || true)"
nopass_files="${nopass_files% }"
if [[ -n "$nopass_files" ]]; then
    printf '  NOPASSWD sudoers        : present (%s)\n' "$nopass_files"
else
    printf '  NOPASSWD sudoers        : not found\n'
fi

if (( HOST_MISMATCH )); then
    printf '  hostname/hosts          : [WARN] mismatch detected (see Device section; sudo may warn "unable to resolve host")\n'
else
    printf '  hostname/hosts          : consistent\n'
fi

human_users="$(awk -F: '$3>=1000 && $3<60000 {print $1}' /etc/passwd 2>/dev/null | tr '\n' ' ' || true)"
human_users="${human_users% }"
printf '  Local login users       : %s\n' "${human_users:-none detected}"
printf '  Image default creds     : user "user" (password "1"), root empty password, passwordless sudo.\n'
printf '    [WARN] Change these defaults before field use: passwd user; passwd root; review sudoers.\n'

lte_line="$(printf '%s\n' "${NETCTL_OUT:-}" | sed -n 's/^LTE mode[[:space:]]*:[[:space:]]*//p' | head -n1 || true)"
if [[ "${lte_line:-}" == off* ]]; then
    printf '  LTE                     : off (ModemManager stopped; LTE stack removed by design)\n'
else
    if command -v systemctl >/dev/null 2>&1; then
        mm_state="$(timeout 5 systemctl is-active ModemManager 2>/dev/null || true)"
    else
        mm_state="unknown"
    fi
    printf '  LTE / ModemManager      : %s%s\n' "${mm_state:-unknown}" "${lte_line:+ (net-ctl: $lte_line)}"
fi
printf '  SSH access              : default image uses dropbear; no root-login inspection performed.\n'

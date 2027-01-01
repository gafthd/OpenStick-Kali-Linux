#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6 || true)"

ALL_GROUPS=(wifi net web ad lab blue)

usage() {
    cat <<'EOF'
Usage: install-toolkit.sh [options] <group>...
       install-toolkit.sh --list

Install optional Kali tool groups on the portable stick (staged apt packages
with --no-install-recommends, plus selected pip packages).

Groups: wifi net web ad lab blue all
  wifi  aircrack-ng hcxtools hcxdumptool reaver wifite arp-scan macchanger
  net   dsniff ettercap-text-only hping3 masscan netcat-openbsd socat
        proxychains4 tor ngrep tcpflow iftop nethogs openssh-client autossh
        dosfstools mtools
  web   wpscan commix dalfox feroxbuster nuclei
  ad    python3-pip python3-venv ldapdomaindump krb5-user dnsutils
        impacket-scripts python3-impacket  + pip: certipy-ad bloodhound
  lab   inetsim yara sleuthkit python3-pip  + pip: mitmproxy
  blue  arpwatch yara

Options:
  -y, --yes       assume yes; required when stdin is not a TTY
  --dry-run       print planned commands without changing anything
  --no-update     skip 'apt-get update' if apt lists are already present
  --force         continue even if free space on / is below 200 MiB
  --list          show groups, packages and rough size estimates
  -h, --help      show this help

Notes:
  * Needs root; re-executes through sudo automatically for real installs.
  * apt packages unavailable in the current archive are skipped/reported.
  * Only use one heavy install/job at a time on this 469 MiB RAM device.
EOF
}

group_apt() {
    case "$1" in
        wifi) echo "aircrack-ng hcxtools hcxdumptool reaver wifite arp-scan macchanger" ;;
        net)  echo "dsniff ettercap-text-only hping3 masscan netcat-openbsd socat proxychains4 tor ngrep tcpflow iftop nethogs openssh-client autossh dosfstools mtools" ;;
        web)  echo "wpscan commix dalfox feroxbuster nuclei" ;;
        ad)   echo "python3-pip python3-venv ldapdomaindump krb5-user dnsutils impacket-scripts python3-impacket" ;;
        lab)  echo "inetsim yara sleuthkit python3-pip" ;;
        blue) echo "arpwatch yara" ;;
    esac
}

group_pip() {
    case "$1" in
        ad)  echo "certipy-ad bloodhound" ;;
        lab) echo "mitmproxy" ;;
        *)   echo "" ;;
    esac
}

group_estimate() {
    case "$1" in
        wifi) echo "~60-120 MiB (aircrack-ng/wifite family; wifite may pull extra deps)" ;;
        net)  echo "~40-90 MiB (dsniff/ettercap/hping3/masscan/socat/tor and helpers)" ;;
        web)  echo "~150-350 MiB (wpscan ruby deps, nuclei templates, feroxbuster binary)" ;;
        ad)   echo "~100-250 MiB + pip (certipy-ad, bloodhound); pip wheels need temp space" ;;
        lab)  echo "~150-300 MiB + pip (mitmproxy); inetsim may pull Perl/network deps" ;;
        blue) echo "~15-40 MiB (arpwatch, yara)" ;;
    esac
}

group_cmds() {
    case "$1" in
        wifi) echo "aircrack-ng hcxpcapngtool hcxdumptool reaver wifite arp-scan macchanger" ;;
        net)  echo "dsniff ettercap hping3 masscan nc socat proxychains4 tor ngrep tcpflow iftop nethogs ssh autossh mkfs.vfat mcopy" ;;
        web)  echo "wpscan commix dalfox feroxbuster nuclei" ;;
        ad)   echo "pip3 ldapdomaindump kinit dig impacket-smbserver certipy bloodhound-python" ;;
        lab)  echo "inetsim yara fls mitmproxy" ;;
        blue) echo "arpwatch yara" ;;
    esac
}

list_groups() {
    echo "Optional tool groups:"
    for g in "${ALL_GROUPS[@]}"; do
        local apt pkgs pip_pkgs apt_n pip_n
        apt="$(group_apt "$g")"
        pip_pkgs="$(group_pip "$g")"
        # shellcheck disable=SC2086
        set -- $apt
        apt_n=$#
        # shellcheck disable=SC2086
        set -- $pip_pkgs
        pip_n=$#
        printf '  %-5s (%d apt%s): %s\n' "$g" "$apt_n" "$( (( pip_n > 0 )) && echo " + $pip_n pip" || true )" "$apt"
        if [[ -n "$pip_pkgs" ]]; then
            printf '        pip: %s\n' "$pip_pkgs"
        fi
        printf '        estimate: %s\n' "$(group_estimate "$g")"
    done
    echo "  all   = wifi net web ad lab blue"
    echo
    echo "Rough estimates only; actual size depends on already-installed packages and apt deps."
    echo "Availability is checked with 'apt-cache show' after 'apt-get update'; unavailable packages are skipped."
    echo "Disk guard: at least 200 MiB free on / is required unless --force is given."
}

if [[ $# -eq 0 ]]; then
    list_groups
    exit 0
fi

YES=0
DRY_RUN=0
NO_UPDATE=0
FORCE=0
LIST_ONLY=0
REQUESTED=()

for arg in "$@"; do
    case "$arg" in
        -y|--yes) YES=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --no-update) NO_UPDATE=1 ;;
        --force) FORCE=1 ;;
        --list) LIST_ONLY=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "ERROR: unknown option: $arg" >&2; usage >&2; exit 2 ;;
        *) REQUESTED+=("$arg") ;;
    esac
done

if (( LIST_ONLY )); then
    list_groups
    exit 0
fi

if (( ${#REQUESTED[@]} == 0 )); then
    list_groups
    exit 0
fi

# Expand/dedupe/validate groups before doing anything.
declare -A SEEN_GROUP=()
SELECTED_GROUPS=()
for g in "${REQUESTED[@]}"; do
    if [[ "$g" == "all" ]]; then
        expand=(wifi net web ad lab blue)
    else
        expand=("$g")
    fi
    for x in "${expand[@]}"; do
        case "$x" in
            wifi|net|web|ad|lab|blue) ;;
            *) echo "ERROR: unknown group: $x" >&2; usage >&2; exit 2 ;;
        esac
        if [[ -z "${SEEN_GROUP[$x]:-}" ]]; then
            SEEN_GROUP[$x]=1
            SELECTED_GROUPS+=("$x")
        fi
    done
done

if (( DRY_RUN )); then
    echo "DRY RUN: no changes will be made."
    echo "Remote/device writes and package installs are skipped."
    echo
    if (( NO_UPDATE )); then
        echo "Planned apt list check: reuse existing /var/lib/apt/lists (--no-update)"
    else
        echo "Planned command: apt-get update"
    fi
    echo "Planned availability check: apt-cache show <pkg> (unavailable packages skipped)"
    echo "Planned disk guard: require >= 200 MiB free on / unless --force"
    echo
    for g in "${SELECTED_GROUPS[@]}"; do
        apt_list="$(group_apt "$g")"
        pip_list="$(group_pip "$g")"
        if [[ -n "$pip_list" ]] && ! grep -qw 'python3-pip' <<<"$apt_list"; then
            apt_list="$apt_list python3-pip"
        fi
        echo "[$g] apt:"
        if [[ -n "$apt_list" ]]; then
            echo "  apt-get install -y --no-install-recommends $apt_list"
        else
            echo "  (no apt packages)"
        fi
        if [[ -n "$pip_list" ]]; then
            echo "[$g] pip:"
            for pkg in $pip_list; do
                echo "  python3 -m pip install --break-system-packages --disable-pip-version-check $pkg"
            done
        fi
    done
    echo
    echo "If apt lists are empty, omit --no-update so 'apt-get update' runs first."
    exit 0
fi

# Confirm interactively; require -y for non-interactive use.
if (( ! YES )) && [[ ! -t 0 ]]; then
    echo "ERROR: non-interactive input detected; re-run with -y/--yes to install." >&2
    exit 1
fi

# Re-exec as root for the real install (after cheap list/dry-run/non-tty checks).
if [[ $EUID -ne 0 ]]; then
    exec sudo -- "$SCRIPT_PATH" "$@"
fi

REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6 || true)"

# Disk space guard.
avail_kb="$(df -Pk / | awk 'NR==2 {print $4}' || true)"
[[ "$avail_kb" =~ ^[0-9]+$ ]] || avail_kb=0
avail_mib=$(( avail_kb / 1024 ))
echo "Free space on /: ${avail_mib} MiB"
if (( avail_kb < 204800 )); then
    if (( FORCE )); then
        echo "WARNING: less than 200 MiB free on /; continuing because --force was given." >&2
    else
        echo "ERROR: less than 200 MiB free on / (${avail_mib} MiB); aborting. Use --force to override." >&2
        exit 1
    fi
fi

echo "NOTE: device has ~469 MiB RAM; run only one heavy install or tool at a time."

if (( ! YES )); then
    echo "About to install groups: ${SELECTED_GROUPS[*]}"
    read -r -p "Proceed with apt-get update/install and pip installs? [y/N] " answer
    case "$answer" in
        y|Y|yes|YES) ;;
        *) echo "Aborted."; exit 0 ;;
    esac
fi

# Ensure apt lists exist.
lists_present() {
    compgen -G "/var/lib/apt/lists/*Packages*" >/dev/null 2>&1
}

if (( NO_UPDATE )); then
    if lists_present; then
        echo "Skipping apt-get update (--no-update; apt lists present)."
    else
        echo "ERROR: --no-update given but /var/lib/apt/lists has no package lists; run without --no-update." >&2
        exit 1
    fi
else
    echo "Updating apt lists (apt-get update)..."
    if ! DEBIAN_FRONTEND=noninteractive apt-get update; then
        echo "ERROR: apt-get update failed." >&2
        exit 1
    fi
fi

is_installed() {
    dpkg-query -W -f='${Status}\n' "$1" 2>/dev/null | grep -q '^install ok installed$'
}

declare -A TO_INSTALL=()
declare -A SKIPPED=()
declare -A ALREADY=()
declare -A GROUP_PIP=()
declare -A PIP_SKIP_UNKNOWN=()

total_to_install=0
total_pip=0
total_skipped=0

for g in "${SELECTED_GROUPS[@]}"; do
    apt_list="$(group_apt "$g")"
    pip_list="$(group_pip "$g")"
    # Ensure python3-pip is present in the install set when pip packages are requested.
    if [[ -n "$pip_list" ]] && ! grep -qw 'python3-pip' <<<"$apt_list"; then
        apt_list="$apt_list python3-pip"
    fi
    to_install=()
    skipped=()
    already=()
    # shellcheck disable=SC2086
    for pkg in $apt_list; do
        if apt-cache show "$pkg" >/dev/null 2>&1; then
            if is_installed "$pkg"; then
                already+=("$pkg")
            else
                to_install+=("$pkg")
            fi
        else
            skipped+=("$pkg")
        fi
    done
    TO_INSTALL[$g]="${to_install[*]:-}"
    SKIPPED[$g]="${skipped[*]:-}"
    ALREADY[$g]="${already[*]:-}"
    GROUP_PIP[$g]="$pip_list"
    total_to_install=$(( total_to_install + ${#to_install[@]} ))
    total_skipped=$(( total_skipped + ${#skipped[@]} ))
    if [[ -n "$pip_list" ]]; then
        # shellcheck disable=SC2086
        set -- $pip_list
        total_pip=$(( total_pip + $# ))
    fi

    echo
    echo "[$g]"
    echo "  apt requested : $apt_list"
    if (( ${#to_install[@]} )); then
        echo "  to install    : ${to_install[*]}"
    else
        echo "  to install    : (none)"
    fi
    if (( ${#already[@]} )); then
        echo "  already present: ${already[*]}"
    fi
    if (( ${#skipped[@]} )); then
        echo "  unavailable (skipped): ${skipped[*]}"
    fi
    if [[ -n "$pip_list" ]]; then
        echo "  pip requested : $pip_list"
    fi
done

echo
echo "Plan: ${#SELECTED_GROUPS[@]} group(s), $total_to_install apt package(s) to install, $total_pip pip package(s), $total_skipped unavailable package(s) skipped."

errors=0
pip_errors=0
successes=0

for g in "${SELECTED_GROUPS[@]}"; do
    pkgs="${TO_INSTALL[$g]:-}"
    if [[ -z "$pkgs" ]]; then
        echo "[$g] no apt packages to install."
        continue
    fi
    # shellcheck disable=SC2086
    set -- $pkgs
    echo
    echo "[$g] apt-get install -y --no-install-recommends $*"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"; then
        successes=$(( successes + 1 ))
    else
        echo "ERROR: apt-get install failed for group '$g'." >&2
        errors=$(( errors + 1 ))
    fi
done

for g in "${SELECTED_GROUPS[@]}"; do
    pip_list="${GROUP_PIP[$g]:-}"
    [[ -n "$pip_list" ]] || continue
    if ! python3 -m pip --version >/dev/null 2>&1; then
        echo "ERROR: python3 -m pip is not available; skipping pip packages for '$g': $pip_list" >&2
        pip_errors=$(( pip_errors + 1 ))
        continue
    fi
    for pkg in $pip_list; do
        echo
        echo "[$g] python3 -m pip install --break-system-packages --disable-pip-version-check $pkg"
        if python3 -m pip install --break-system-packages --disable-pip-version-check "$pkg"; then
            successes=$(( successes + 1 ))
        else
            echo "WARNING: pip install failed for '$pkg' (continuing)." >&2
            pip_errors=$(( pip_errors + 1 ))
        fi
    done
done

echo
avail_after_kb="$(df -Pk / | awk 'NR==2 {print $4}' || true)"
[[ "$avail_after_kb" =~ ^[0-9]+$ ]] || avail_after_kb=0
echo "Free space on / after: $(( avail_after_kb / 1024 )) MiB"
df -h / 2>/dev/null | sed 's/^/  /' || true

echo
echo "Command verification (selected groups):"
declare -A VERIFIED=()
for g in "${SELECTED_GROUPS[@]}"; do
    cmds="$(group_cmds "$g")"
    for cmd in $cmds; do
        if [[ -n "${VERIFIED[$cmd]:-}" ]]; then
            continue
        fi
        VERIFIED[$cmd]=1
        if command -v "$cmd" >/dev/null 2>&1; then
            printf '  [ok]      %-20s %s\n' "$cmd" "$(command -v "$cmd")"
        else
            printf '  [missing] %s\n' "$cmd"
        fi
    done
done

echo
echo "Hint: run 'apt-get clean' to reclaim cached .deb space on this small disk."

if (( (errors + pip_errors) > 0 )); then
    if (( successes == 0 )); then
        echo "ERROR: no packages were installed due to errors." >&2
        exit 1
    fi
    echo "Completed with some errors ($errors apt failure(s), $pip_errors pip failure(s)); other installs succeeded."
fi
exit 0

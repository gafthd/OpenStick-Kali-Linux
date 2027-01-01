#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
TEMPLATE_DIR="/etc/gt/templates"
GADGET_ROOT="/sys/kernel/config/usb_gadget"
UNIT_FILE="/etc/systemd/system/usb-gadget.service"
BACKUP_FILE="$LOG_DIR/usb-gadget.service.bak"

usage() {
  cat <<'EOF'
gadget.sh - safe wrapper around the OpenStick USB gadget manager (gt)

USAGE
  gadget.sh list
  gadget.sh status
  gadget.sh switch <template> [gadget-name] [--force]
  gadget.sh restore
  gadget.sh persist <template> [gadget-name]
  gadget.sh help

COMMANDS
  list
      List available templates in /etc/gt/templates/*.scheme together with the
      currently active gadget(s) from configfs.

  status
      (root) Show active gadgets (UDC, functions, configs), a summary from
      'gt config show', the current SSH connection path and loaded usb_f_*
      kernel modules.
      WARNING: if your SSH client is in 172.16.0.0/24 you are connected over
      the USB gadget network; switching away from ncm-acm will drop you.

  switch <template> [gadget-name] [--force]
      (root) Remove all currently active gadget(s) and load <template>.scheme
      as <gadget-name>. <template> may be given with or without '.scheme'.
      Default gadget-name is the template basename (e.g. hid, mass, rndis-os-desc).
      Refuses to switch away from ncm-acm when the current SSH session is over
      the USB network (client 172.16.*), unless --force is given.
      On failure it attempts to roll back to the default ncm-acm gadget.
      This does NOT change boot persistence; use 'persist' for that.

  restore
      (root) Switch back to the default gadget: ncm-acm.scheme as 'ncm-acm'.
      Waits up to 10s for usb0 and shows its addresses plus a br0 hint.

  persist <template> [gadget-name]
      (root) Update /etc/systemd/system/usb-gadget.service so the chosen
      template loads at boot. The original unit is backed up to:
        <tools-dir>/logs/usb-gadget.service.bak
      ExecStart, ExecStop, Description and ExecStartPre modprobe lines are
      rewritten based on the function 'type = "..."' entries in the scheme.
      The running gadget is NOT changed until you switch/restart/reboot.
      To undo: copy the backup back over usb-gadget.service and run
      'sudo systemctl daemon-reload'.

CAVEATS
  * Removing/switching the active gadget disconnects the USB device from the
    host. In particular, leaving ncm-acm drops usb0 (USB network, SSH via
    172.16.0.1) and ttyGS0 (CDC ACM serial console).
  * Safe ways to switch:
      - SSH over Wi-Fi: user@<wlan0-ip> (if wlan0 is up)
      - local serial console (ttyGS0), or a local script triggered physically
  * --force will kill the current USB SSH session; the command keeps running
    on the stick, but you lose the output/session.
  * 'gt load' may need the matching usb_f_* modules for the new gadget; if
    loading fails, check 'dmesg' and 'gadget.sh status'.
  * Use only on systems you own or are authorized to test.

EXAMPLES
  sudo gadget.sh list
  sudo gadget.sh status
  sudo gadget.sh switch hid --force        # from USB SSH (session will drop)
  sudo gadget.sh switch rndis rndis-net    # from Wi-Fi SSH / serial
  sudo gadget.sh restore
  sudo gadget.sh persist hid
  sudo gadget.sh persist mass my-mass
EOF
}

real_user_name() {
  local u="${SUDO_USER:-${USER:-}}"
  if [[ -z "$u" || "$u" == "root" ]]; then
    if [[ -d "$TOOLS_DIR" ]]; then
      u="$(stat -c '%U' "$TOOLS_DIR" 2>/dev/null || true)"
    fi
  fi
  if [[ -z "$u" || "$u" == "UNKNOWN" ]]; then
    if getent passwd user >/dev/null 2>&1; then
      u="user"
    else
      u="root"
    fi
  fi
  printf '%s' "$u"
}

REAL_USER="$(real_user_name)"
REAL_HOME="$(getent passwd "$REAL_USER" 2>/dev/null | cut -d: -f6 || true)"
if [[ -z "${REAL_HOME:-}" ]]; then
  REAL_HOME="/home/$REAL_USER"
fi

require_root() {
  if [[ $EUID -ne 0 ]]; then
    local ssh_conn="${STICK_SSH_CONNECTION:-${SSH_CONNECTION:-}}"
    local ssh_client="${STICK_SSH_CLIENT:-${SSH_CLIENT:-}}"
    exec sudo -- /usr/bin/env \
      "STICK_SSH_CONNECTION=$ssh_conn" \
      "STICK_SSH_CLIENT=$ssh_client" \
      "$SCRIPT_PATH" "$@"
  fi
}

ensure_log_dir() {
  mkdir -p "$LOG_DIR"
  if [[ -n "${REAL_USER:-}" && "$REAL_USER" != "root" ]] && id "$REAL_USER" >/dev/null 2>&1; then
    chown -R "$REAL_USER": "$LOG_DIR" || true
  fi
}

ssh_client_ip() {
  local conn="${STICK_SSH_CONNECTION:-${SSH_CONNECTION:-}}"
  if [[ -z "$conn" ]]; then
    conn="${STICK_SSH_CLIENT:-${SSH_CLIENT:-}}"
  fi
  if [[ -n "$conn" ]]; then
    printf '%s\n' "$conn" | awk '{print $1}'
  fi
}

is_ssh_over_usb() {
  local ip
  ip="$(ssh_client_ip || true)"
  [[ "$ip" == 172.16.* ]]
}

wifi_ip_hint() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 -o addr show wlan0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
  fi
  if [[ -n "$ip" ]]; then
    printf '%s' "$ip"
  else
    printf '%s' "<wlan0-ip>"
  fi
}

active_gadgets() {
  local d
  shopt -s nullglob
  local dirs=("$GADGET_ROOT"/*)
  for d in "${dirs[@]}"; do
    if [[ -d "$d" ]]; then
      basename "$d"
    fi
  done
}

template_desc() {
  local base="$1" file="$2" line=""
  case "$base" in
    ncm-acm)      printf '%s' "NCM network (usb0) + CDC ACM serial console (ttyGS0) [default]"; return 0 ;;
    acm)          printf '%s' "CDC ACM serial port (ttyGS0)"; return 0 ;;
    acm-ecm)      printf '%s' "CDC ACM serial + CDC ECM Ethernet"; return 0 ;;
    ecm)          printf '%s' "CDC ECM Ethernet"; return 0 ;;
    cdc-ecm)      printf '%s' "CDC ECM Ethernet (Windows OS descriptor variant)"; return 0 ;;
    rndis-os-desc) printf '%s' "RNDIS Ethernet with Windows OS descriptor"; return 0 ;;
    hid)          printf '%s' "HID keyboard boot device (/dev/hidg0)"; return 0 ;;
    mass)         printf '%s' "USB mass storage (LUN0 mass.img, LUN1 empty CD-ROM)"; return 0 ;;
    uvc)          printf '%s' "USB Video Class (webcam)"; return 0 ;;
    uac1)         printf '%s' "USB Audio Class 1.0"; return 0 ;;
    uac2)         printf '%s' "USB Audio Class 2.0"; return 0 ;;
    midi)         printf '%s' "USB MIDI"; return 0 ;;
    midi2)        printf '%s' "USB MIDI 2.0"; return 0 ;;
    ffs)          printf '%s' "FunctionFS (userspace USB functions)"; return 0 ;;
    bmc)          printf '%s' "BMC composite (HID + mass storage)"; return 0 ;;
    bluetooth)    printf '%s' "Bluetooth USB gadget"; return 0 ;;
  esac
  line="$(sed -n 's/^#[[:space:]]*//p' "$file" 2>/dev/null | sed '/^[[:space:]]*$/d' | head -n1 || true)"
  if [[ -n "$line" ]]; then
    printf '%s' "$line"
  else
    printf '%s' "template $base"
  fi
}

validate_template() {
  local raw="$1" base file
  base="${raw%.scheme}"
  if [[ ! "$base" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "Error: invalid template name '$raw'." >&2
    return 1
  fi
  file="$TEMPLATE_DIR/${base}.scheme"
  if [[ ! -f "$file" ]]; then
    echo "Error: template '$file' not found. Run 'gadget.sh list' to see available templates." >&2
    return 1
  fi
  printf '%s' "$base"
}

validate_gadget_name() {
  local n="$1"
  if [[ ! "$n" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$n" == "help" ]]; then
    echo "Error: invalid gadget name '$n' (use letters, digits, '.', '_' or '-')." >&2
    return 1
  fi
}

show_active_functions() {
  local name="$1"
  local gdir="$GADGET_ROOT/$name"
  local funcs=() f names=()
  shopt -s nullglob
  funcs=("$gdir"/functions/*)
  if (( ${#funcs[@]} == 0 )); then
    echo "  Functions: (none)"
  else
    for f in "${funcs[@]}"; do
      names+=("$(basename "$f")")
    done
    echo "  Functions: ${names[*]}"
  fi
}

cmd_list() {
  echo "Available USB gadget templates ($TEMPLATE_DIR):"
  shopt -s nullglob
  local files=("$TEMPLATE_DIR"/*.scheme)
  if (( ${#files[@]} == 0 )); then
    echo "  (no *.scheme templates found)"
  else
    local f base
    for f in "${files[@]}"; do
      base="$(basename "$f" .scheme)"
      printf '  %-16s %s\n' "$base" "$(template_desc "$base" "$f")"
    done
  fi
  echo
  local active=()
  mapfile -t active < <(active_gadgets)
  if (( ${#active[@]} == 0 )); then
    echo "Current active gadget: none"
  else
    echo "Current active gadget(s): ${active[*]}"
    local g udc
    for g in "${active[@]}"; do
      udc="$(cat "$GADGET_ROOT/$g/UDC" 2>/dev/null || true)"
      printf '  %-16s UDC: %s\n' "$g" "${udc:-(unbound)}"
    done
  fi
  echo
  echo "Switch:  sudo gadget.sh switch <template> [gadget-name] [--force]"
  echo "Persist: sudo gadget.sh persist <template> [gadget-name]"
}

cmd_status() {
  if (( $# > 0 )); then
    echo "Error: 'status' takes no arguments." >&2
    return 2
  fi
  echo "=== Active USB gadgets ($GADGET_ROOT) ==="
  local active=()
  mapfile -t active < <(active_gadgets)
  if (( ${#active[@]} == 0 )); then
    echo "  (none)"
  else
    local g gdir udc
    for g in "${active[@]}"; do
      gdir="$GADGET_ROOT/$g"
      echo "Gadget: $g"
      udc="$(cat "$gdir/UDC" 2>/dev/null || true)"
      echo "  UDC: ${udc:-(unbound / empty)}"
      show_active_functions "$g"

      echo "  Configs:"
      shopt -s nullglob
      local cfgs=("$gdir"/configs/*)
      if (( ${#cfgs[@]} == 0 )); then
        echo "    (none)"
      else
        local c syms=() s snames=()
        for c in "${cfgs[@]}"; do
          echo "    $(basename "$c")"
          syms=("$c"/*)
          snames=()
          for s in "${syms[@]}"; do
            snames+=("$(basename "$s")")
          done
          if (( ${#snames[@]} > 0 )); then
            echo "      linked functions: ${snames[*]}"
          fi
        done
      fi

      if command -v gt >/dev/null 2>&1; then
        local out=""
        out="$(gt config show "$g" 2>&1 || true)"
        if [[ -n "$out" ]]; then
          echo "  gt config show $g:"
          printf '%s\n' "$out" | sed -n '1,20s/^/    /p'
        fi
      fi
      echo
    done
  fi

  echo "=== SSH connection path ==="
  local cip=""
  cip="$(ssh_client_ip || true)"
  if [[ -z "$cip" ]]; then
    echo "  SSH_CONNECTION is not set (local console / serial session, or env was stripped)."
  else
    echo "  SSH client address: $cip"
    if is_ssh_over_usb; then
      echo "  WARNING: SSH is running over the USB gadget network (172.16.x.x)."
      echo "  Removing or switching the active gadget will DROP this SSH session."
      echo "  Use Wi-Fi SSH ($(wifi_ip_hint)) or the serial console (ttyGS0) instead."
    else
      echo "  SSH is not over the 172.16.x.x USB network (switching gadgets is safe for this session)."
    fi
  fi

  echo
  echo "=== USB gadget kernel modules ==="
  local mods=""
  if command -v lsmod >/dev/null 2>&1; then
    mods="$(lsmod | grep -E '^(usb_f_|libcomposite)' || true)"
  fi
  if [[ -n "$mods" ]]; then
    printf '%s\n' "$mods"
  else
    echo "  (no usb_f_* / libcomposite modules listed)"
  fi
}

remove_gadget() {
  local name="$1" i
  if [[ ! -d "$GADGET_ROOT/$name" ]]; then
    return 0
  fi
  echo "Removing active gadget '$name'..."
  if ! gt rm -rf "$name"; then
    echo "Error: 'gt rm -rf $name' failed." >&2
    return 1
  fi
  for i in $(seq 1 30); do
    if [[ ! -d "$GADGET_ROOT/$name" ]]; then
      return 0
    fi
    sleep 0.1
  done
  echo "Error: gadget '$name' still present in $GADGET_ROOT after removal." >&2
  return 1
}

do_switch() {
  local base="$1" name="$2" force="$3"
  local active=()
  mapfile -t active < <(active_gadgets)

  if (( ${#active[@]} > 0 )) && is_ssh_over_usb && [[ "$base" != "ncm-acm" ]] && (( force == 0 )); then
    local cip wifi
    cip="$(ssh_client_ip || true)"
    wifi="$(wifi_ip_hint)"
    cat >&2 <<EOF
Error: refusing to switch to '$base' while this SSH session runs over the USB gadget.
  SSH client: $cip (USB network 172.16.0.0/24)
  Active gadget(s): ${active[*]}
Switching removes the active gadget and will immediately drop usb0, ttyGS0 and this SSH session.
Connect over Wi-Fi SSH (user@$wifi) or the serial console (ttyGS0 on the host) and retry.
Use --force only if you accept losing this SSH session.
EOF
    return 1
  fi

  if ! command -v gt >/dev/null 2>&1; then
    echo "Error: 'gt' (gadget-tools) not found in PATH." >&2
    return 1
  fi

  local n
  for n in "${active[@]}"; do
    remove_gadget "$n"
  done

  echo "Loading gadget scheme '${base}.scheme' as '${name}'..."
  if ! gt load "${base}.scheme" "$name"; then
    echo "Error: failed to load '${base}.scheme' as '${name}'." >&2
    if [[ -d "$GADGET_ROOT/$name" ]]; then
      gt rm -rf "$name" || true
    fi
    if [[ "$base" != "ncm-acm" && -f "$TEMPLATE_DIR/ncm-acm.scheme" ]]; then
      echo "Rolling back to default gadget 'ncm-acm'..." >&2
      if gt load ncm-acm.scheme ncm-acm; then
        echo "Rollback succeeded: active gadget is 'ncm-acm'." >&2
      else
        echo "Rollback FAILED: no USB gadget is active. Use serial console/re-plug, then 'gadget.sh restore'." >&2
      fi
    fi
    return 1
  fi

  if [[ ! -d "$GADGET_ROOT/$name" ]]; then
    echo "Error: gt load reported success, but $GADGET_ROOT/$name does not exist." >&2
    return 1
  fi

  local udc=""
  udc="$(cat "$GADGET_ROOT/$name/UDC" 2>/dev/null || true)"
  echo "Active gadget: $name (UDC: ${udc:-(unbound)})"
  show_active_functions "$name"

  if [[ "$base" != "ncm-acm" ]]; then
    echo
    echo "NOTE: '$base' does not provide the default NCM network (usb0) / CDC ACM console (ttyGS0)."
    echo "      Use Wi-Fi SSH ($(wifi_ip_hint)) or the serial console from now on;"
    echo "      USB networking and USB SSH are gone until 'gadget.sh restore' or re-plug of the persisted default."
  fi
  if [[ -z "$udc" ]]; then
    echo "Warning: UDC is empty; the gadget may not be bound to the USB controller yet." >&2
  fi
}

cmd_switch() {
  local force=0 positional=()
  while (( $# > 0 )); do
    case "$1" in
      --force|-f)
        force=1
        ;;
      --)
        shift
        while (( $# > 0 )); do
          positional+=("$1")
          shift
        done
        break
        ;;
      -*)
        echo "Error: unknown option '$1'." >&2
        return 2
        ;;
      *)
        positional+=("$1")
        ;;
    esac
    shift
  done
  if (( ${#positional[@]} < 1 || ${#positional[@]} > 2 )); then
    echo "Usage: gadget.sh switch <template> [gadget-name] [--force]" >&2
    return 2
  fi
  local base name
  base="$(validate_template "${positional[0]}")"
  name="${positional[1]:-$base}"
  validate_gadget_name "$name"
  do_switch "$base" "$name" "$force"

  local suffix=""
  if [[ "$name" != "$base" ]]; then
    suffix=" $name"
  fi
  echo
  echo "Reminder: this change is NOT persistent across reboot."
  echo "Persist it with: sudo gadget.sh persist ${base}${suffix}"
  echo "or edit $UNIT_FILE (e.g. 'sudo systemctl edit usb-gadget.service')."
}

cmd_restore() {
  if (( $# > 0 )); then
    echo "Error: 'restore' takes no arguments." >&2
    return 2
  fi
  local active=()
  mapfile -t active < <(active_gadgets)
  if (( ${#active[@]} == 1 )) && [[ "${active[0]}" == "ncm-acm" ]]; then
    local cur_udc=""
    cur_udc="$(cat "$GADGET_ROOT/ncm-acm/UDC" 2>/dev/null || true)"
    if [[ -n "$cur_udc" ]]; then
      echo "Gadget 'ncm-acm' is already active (UDC: $cur_udc); no reload needed."
    else
      do_switch "ncm-acm" "ncm-acm" 0
    fi
  else
    do_switch "ncm-acm" "ncm-acm" 0
  fi

  echo
  echo "Waiting up to 10s for usb0 to appear..."
  local i ok=0
  for i in $(seq 1 50); do
    if ip link show usb0 >/dev/null 2>&1; then
      ok=1
      break
    fi
    sleep 0.2
  done
  if (( ok == 1 )); then
    echo "usb0 is present:"
    ip -br addr show usb0 || true
    echo "Host-side hint: NetworkManager should reconnect the USB Ethernet profile (usb-port)."
    echo "Stick bridge br0 should carry 172.16.0.1/24:"
    ip -br addr show br0 2>/dev/null || echo "  (br0 not present yet; check NetworkManager)"
  else
    echo "Warning: usb0 did not appear within 10s. Check 'ip link', 'dmesg' and 'lsmod | grep usb_f_ncm'." >&2
  fi
  echo
  echo "Default gadget 'ncm-acm' restored (usb0 NCM + ttyGS0 serial console)."
}

rewrite_gadget_unit() {
  local unit="$1" base="$2" name="$3"
  shift 3
  local mods=("$@")
  python3 - "$unit" "$base" "$name" "${mods[@]}" <<'PY'
import os
import sys

unit_path, base, name = sys.argv[1], sys.argv[2], sys.argv[3]
mods = sys.argv[4:]

with open(unit_path, 'r', encoding='utf-8') as fh:
    lines = fh.read().splitlines()

desc = f"Description=Load USB gadget scheme ({base})"
start_line = f"ExecStart=/usr/bin/gt load {base}.scheme {name}"
stop_line = f"ExecStop=/usr/bin/gt rm -rf {name}"
pre_lines = [f"ExecStartPre=/usr/sbin/modprobe {m}" for m in mods]

out = []
section = None
desc_done = False
pre_done = False
start_done = False
stop_done = False

for line in lines:
    stripped = line.strip()
    if stripped.startswith('[') and stripped.endswith(']'):
        section = stripped[1:-1]
        out.append(line)
        continue
    if section == 'Unit' and stripped.startswith('Description='):
        if not desc_done:
            out.append(desc)
            desc_done = True
        continue
    if section == 'Service':
        if stripped.startswith('ExecStartPre=') and 'modprobe' in stripped:
            if not pre_done:
                out.extend(pre_lines)
                pre_done = True
            continue
        if stripped.startswith('ExecStart='):
            if not start_done:
                out.append(start_line)
                start_done = True
            continue
        if stripped.startswith('ExecStop='):
            if not stop_done:
                out.append(stop_line)
                stop_done = True
            continue
    out.append(line)


def section_bounds(lst, sec):
    start_i = None
    for i, line in enumerate(lst):
        if line.strip() == f'[{sec}]':
            start_i = i
            break
    if start_i is None:
        raise SystemExit(f"error: unit is missing [{sec}] section")
    end_i = len(lst)
    for j in range(start_i + 1, len(lst)):
        s = lst[j].strip()
        if s.startswith('[') and s.endswith(']'):
            end_i = j
            break
    return start_i, end_i


if not desc_done:
    i, _ = section_bounds(out, 'Unit')
    out.insert(i + 1, desc)

if not pre_done or not start_done or not stop_done:
    s_i, e_i = section_bounds(out, 'Service')
    additions = []
    if not pre_done:
        additions.extend(pre_lines)
    if not start_done:
        additions.append(start_line)
    if not stop_done:
        additions.append(stop_line)
    insert_at = e_i
    if not pre_done:
        for k in range(s_i + 1, e_i):
            if out[k].strip().startswith('ExecStart='):
                insert_at = k
                break
    out[insert_at:insert_at] = additions

tmp_path = f"{unit_path}.tmp.{os.getpid()}"
with open(tmp_path, 'w', encoding='utf-8') as fh:
    fh.write('\n'.join(out) + '\n')
os.chmod(tmp_path, 0o644)
print(tmp_path)
PY
}

cmd_persist() {
  local positional=()
  while (( $# > 0 )); do
    case "$1" in
      --)
        shift
        while (( $# > 0 )); do
          positional+=("$1")
          shift
        done
        break
        ;;
      -*)
        echo "Error: unknown option '$1'." >&2
        return 2
        ;;
      *)
        positional+=("$1")
        ;;
    esac
    shift
  done
  if (( ${#positional[@]} < 1 || ${#positional[@]} > 2 )); then
    echo "Usage: gadget.sh persist <template> [gadget-name]" >&2
    return 2
  fi
  local base name tpl_file
  base="$(validate_template "${positional[0]}")"
  name="${positional[1]:-$base}"
  validate_gadget_name "$name"
  tpl_file="$TEMPLATE_DIR/${base}.scheme"

  if [[ ! -f "$UNIT_FILE" ]]; then
    echo "Error: unit file '$UNIT_FILE' not found." >&2
    return 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required to rewrite the unit file." >&2
    echo "Install it with: sudo apt-get update && sudo apt-get install -y --no-install-recommends python3" >&2
    return 1
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: systemctl not found; cannot reload systemd." >&2
    return 1
  fi

  # Collect function types from the scheme: type = "hid"; etc.
  local types=() t
  mapfile -t types < <(
    grep -E '^[[:space:]]*type[[:space:]]*=' "$tpl_file" \
      | sed -n 's/.*type[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
      | awk '!seen[$0]++'
  )

  local mods=(libcomposite) m
  for t in "${types[@]}"; do
    case "$t" in
      hid)           m="usb_f_hid" ;;
      mass_storage)  m="usb_f_mass_storage" ;;
      rndis)         m="usb_f_rndis" ;;
      ncm)           m="usb_f_ncm" ;;
      acm)           m="usb_f_acm" ;;
      ecm)           m="usb_f_ecm" ;;
      uac1)          m="usb_f_uac1" ;;
      uac2)          m="usb_f_uac2" ;;
      uvc)           m="usb_f_uvc" ;;
      midi)          m="usb_f_midi" ;;
      serial)        m="usb_f_serial" ;;
      ffs)           m="usb_f_fs" ;;
      *)
        echo "Note: unknown USB function type '$t' in $tpl_file; no modprobe line added for it." >&2
        continue
        ;;
    esac
    if [[ " ${mods[*]} " != *" $m "* ]]; then
      mods+=("$m")
    fi
  done

  ensure_log_dir
  cp -a "$UNIT_FILE" "$BACKUP_FILE"
  if [[ -n "${REAL_USER:-}" && "$REAL_USER" != "root" ]] && id "$REAL_USER" >/dev/null 2>&1; then
    chown "$REAL_USER": "$BACKUP_FILE" || true
  fi
  echo "Backed up $UNIT_FILE -> $BACKUP_FILE"

  local tmp_unit=""
  tmp_unit="$(rewrite_gadget_unit "$UNIT_FILE" "$base" "$name" "${mods[@]}")"
  if [[ ! -f "$tmp_unit" ]]; then
    echo "Error: failed to generate rewritten unit file." >&2
    return 1
  fi

  local ok=1
  if ! grep -Fxq "ExecStart=/usr/bin/gt load ${base}.scheme ${name}" "$tmp_unit"; then
    echo "Error: rewritten unit is missing expected ExecStart line." >&2
    ok=0
  fi
  if ! grep -Fxq "ExecStop=/usr/bin/gt rm -rf ${name}" "$tmp_unit"; then
    echo "Error: rewritten unit is missing expected ExecStop line." >&2
    ok=0
  fi
  if ! grep -Fxq "ExecStartPre=/usr/sbin/modprobe libcomposite" "$tmp_unit"; then
    echo "Error: rewritten unit is missing libcomposite modprobe line." >&2
    ok=0
  fi
  if (( ok == 0 )); then
    rm -f -- "$tmp_unit"
    return 1
  fi

  mv -f -- "$tmp_unit" "$UNIT_FILE"
  chmod 644 "$UNIT_FILE"
  if ! systemctl daemon-reload; then
    echo "Error: 'systemctl daemon-reload' failed." >&2
    return 1
  fi

  local suffix=""
  if [[ "$name" != "$base" ]]; then
    suffix=" $name"
  fi
  echo "Updated $UNIT_FILE for template '${base}' (gadget name '${name}')."
  echo "  ExecStart: /usr/bin/gt load ${base}.scheme ${name}"
  echo "  ExecStop:  /usr/bin/gt rm -rf ${name}"
  echo "  Modules:   ${mods[*]}"
  echo
  echo "The RUNNING gadget is unchanged until you switch/restart or reboot."
  echo "Apply now with:  sudo gadget.sh switch ${base}${suffix}"
  echo "(or 'sudo systemctl restart usb-gadget.service' from Wi-Fi SSH/serial; over USB this drops the session)."
  echo "Restore the previous unit with:"
  echo "  sudo cp '$BACKUP_FILE' '$UNIT_FILE' && sudo systemctl daemon-reload"
}

main() {
  local cmd="${1:-help}"
  if [[ $# -gt 0 ]]; then
    shift
  fi

  case "$cmd" in
    help|-h|--help)
      usage
      exit 0
      ;;
  esac

  local arg
  for arg in "$@"; do
    case "$arg" in
      -h|--help)
        usage
        exit 0
        ;;
    esac
  done

  case "$cmd" in
    list)
      if (( $# > 0 )); then
        echo "Error: 'list' takes no arguments." >&2
        exit 2
      fi
      cmd_list
      ;;
    status)
      require_root "$cmd" "$@"
      cmd_status "$@"
      ;;
    switch)
      require_root "$cmd" "$@"
      cmd_switch "$@"
      ;;
    restore)
      require_root "$cmd" "$@"
      cmd_restore "$@"
      ;;
    persist)
      require_root "$cmd" "$@"
      cmd_persist "$@"
      ;;
    *)
      echo "Error: unknown command '$cmd'." >&2
      echo "Run 'gadget.sh --help' for usage." >&2
      exit 2
      ;;
  esac
}

main "$@"

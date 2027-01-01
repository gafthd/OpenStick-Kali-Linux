#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
DEFAULT_IMAGE="/home/user/templates/mass.img"
MASS_SCHEME="/etc/gt/templates/mass.scheme"
PATCHED_SCHEME="/etc/gt/templates/stick-mass.scheme"
PATCHED_TEMPLATE="stick-mass"
GADGET_ROOT="/sys/kernel/config/usb_gadget"

usage() {
  cat <<'EOF'
usb-mass.sh - USB mass-storage gadget helper for the OpenStick

USAGE
  usb-mass.sh build <sizeMB> [files...] [--image FILE] [--install-deps]
  usb-mass.sh attach [--image FILE] [--cdrom ISO] [--force]
  usb-mass.sh detach
  usb-mass.sh status
  usb-mass.sh --help

COMMANDS
  build <sizeMB> [files...] [--image FILE] [--install-deps]
      Create a FAT image (default /home/user/templates/mass.img) with the
      given files/directories copied into the FAT directory ::/files.
      sizeMB must be an integer >= 8. Uses FAT32 for >= 64 MB, otherwise
      FAT16; volume label STICK. Default image matches mass.scheme.
      Requires dosfstools (mkfs.vfat) and mtools (mcopy, mmd, mdir).
      If they are missing the script exits 2 with the exact install command,
      unless --install-deps is given (then it runs apt-get automatically).
      build does not need root (unless run via sudo or --install-deps).

  attach [--image FILE] [--cdrom ISO] [--force]
      (root) Attach the mass-storage gadget.
      Without options: loads the stock 'mass.scheme' as gadget 'mass'
      (LUN0 = /home/user/templates/mass.img, LUN1 = empty CD-ROM).
      With --image and/or --cdrom: creates /etc/gt/templates/stick-mass.scheme
      from mass.scheme with the requested LUN file path(s), marks the CD-ROM
      LUN read-only, and loads it as gadget 'stick-mass'.
      The host sees a removable USB disk; nothing autoruns.
      WARNING: this removes the active ncm-acm gadget, dropping usb0 (USB
      network/SSH over 172.16.0.1) and ttyGS0 (serial console). If the current
      SSH session is over the USB network the script refuses unless --force
      is given (which kills that SSH session). Prefer Wi-Fi SSH or serial.

  detach
      (root) Restore the default ncm-acm gadget (usb0 + ttyGS0) via
      'gadget.sh restore'.

  status
      (root) Show default image and patched-scheme status, LUN file entries,
      and the active gadget(s) from configfs.

OPTIONS
  --image FILE     Image file to expose on LUN0 (created by 'build').
  --cdrom ISO      ISO image to expose on LUN1 as read-only CD-ROM.
  --install-deps   Only for build: run
                   sudo apt-get update && sudo apt-get install -y --no-install-recommends dosfstools mtools
  --force, -f      Only for attach: allow switching even when SSH is over USB.
  -h, --help       Show this help.

CAVEATS
  * dosfstools and mtools are not installed by default on the stick. Exact
    install command:
      sudo apt-get update && sudo apt-get install -y --no-install-recommends dosfstools mtools
  * Building/attaching requires reconnecting the USB gadget; keep a Wi-Fi SSH
    session (user@<wlan0-ip> if wlan0 is up) or serial console available.
  * The stock mass.scheme's LUN0 file path is /home/user/templates/mass.img;
    custom paths only live in the generated stick-mass.scheme until removed.
  * Use only on systems you own or are authorized to test.

EXAMPLES
  usb-mass.sh build 256 /home/user/payload.txt --install-deps
  usb-mass.sh build 512 /home/user/dir --image /home/user/templates/data.img
  sudo usb-mass.sh attach
  sudo usb-mass.sh attach --image /home/user/templates/data.img
  sudo usb-mass.sh attach --cdrom /home/user/kali.iso --force
  sudo usb-mass.sh status
  sudo usb-mass.sh detach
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

reexec_root() {
  if [[ $EUID -ne 0 ]]; then
    local ssh_conn="${STICK_SSH_CONNECTION:-${SSH_CONNECTION:-}}"
    local ssh_client="${STICK_SSH_CLIENT:-${SSH_CLIENT:-}}"
    exec sudo -- /usr/bin/env \
      "STICK_SSH_CONNECTION=$ssh_conn" \
      "STICK_SSH_CLIENT=$ssh_client" \
      "$SCRIPT_PATH" "$@"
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

installed_user_exists() {
  [[ -n "${REAL_USER:-}" && "$REAL_USER" != "root" ]] && id "$REAL_USER" >/dev/null 2>&1
}

missing_deps() {
  local c missing=()
  for c in mkfs.vfat mcopy mmd mdir; do
    if ! command -v "$c" >/dev/null 2>&1; then
      missing+=("$c")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    printf '%s' "${missing[*]}"
    return 1
  fi
  return 0
}

APT_DEPS_CMD="sudo apt-get update && sudo apt-get install -y --no-install-recommends dosfstools mtools"

ensure_deps() {
  local install_deps="$1" missing=""
  if missing="$(missing_deps)"; then
    return 0
  fi
  if (( install_deps == 0 )); then
    cat >&2 <<EOF
Error: missing required tools: $missing
Install them with:
  $APT_DEPS_CMD
(or rerun 'usb-mass.sh build ... --install-deps' to run this automatically)
EOF
    exit 2
  fi
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "Error: missing tools ($missing) and apt-get is not available." >&2
    exit 1
  fi
  echo "Missing tools: $missing"
  echo "Installing: $APT_DEPS_CMD"
  if [[ $EUID -eq 0 ]]; then
    apt-get update
    apt-get install -y --no-install-recommends dosfstools mtools
  else
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends dosfstools mtools
  fi
  if ! missing_deps >/dev/null 2>&1; then
    echo "Error: tools still missing after install: $(missing_deps || true)" >&2
    exit 1
  fi
  echo "Dependencies installed."
}

cmd_build() {
  local install_deps=0 image="$DEFAULT_IMAGE" image_given=0
  local positional=()
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --install-deps)
        install_deps=1
        shift
        continue
        ;;
      --image)
        if [[ $# -lt 2 ]]; then
          echo "Error: --image requires a path." >&2
          exit 2
        fi
        image="$2"
        image_given=1
        shift 2
        continue
        ;;
      --image=*)
        image="${1#*=}"
        image_given=1
        shift
        continue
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
        echo "Error: unknown option '$1'. Use 'usb-mass.sh --help'." >&2
        exit 2
        ;;
      *)
        positional+=("$1")
        shift
        continue
        ;;
    esac
  done

  if (( ${#positional[@]} < 1 )); then
    echo "Usage: usb-mass.sh build <sizeMB> [files...] [--image FILE] [--install-deps]" >&2
    exit 2
  fi
  local size="${positional[0]}"
  local files=()
  if (( ${#positional[@]} > 1 )); then
    files=("${positional[@]:1}")
  fi

  if [[ ! "$size" =~ ^[0-9]+$ ]]; then
    echo "Error: sizeMB must be an integer >= 8 (got '$size')." >&2
    exit 2
  fi
  size=$((10#$size))
  if (( size < 8 )); then
    echo "Error: sizeMB must be >= 8 (got $size)." >&2
    exit 2
  fi
  if [[ -z "$image" ]]; then
    echo "Error: --image path must not be empty." >&2
    exit 2
  fi
  if [[ "$image" != /* ]]; then
    image="$PWD/$image"
  fi

  local f
  for f in "${files[@]}"; do
    if [[ ! -e "$f" ]]; then
      echo "Error: input path '$f' does not exist." >&2
      exit 1
    fi
    if [[ ! -r "$f" ]]; then
      echo "Error: input path '$f' is not readable." >&2
      exit 1
    fi
  done

  ensure_deps "$install_deps"

  local parent
  parent="$(dirname -- "$image")"
  local created_dir=0
  if [[ ! -d "$parent" ]]; then
    mkdir -p -- "$parent"
    created_dir=1
  fi
  if [[ ! -w "$parent" ]]; then
    echo "Error: directory '$parent' is not writable by $(id -un)." >&2
    echo "Try running with sudo (image will be chowned to $REAL_USER if applicable)." >&2
    exit 1
  fi

  local tmp_img="${image}.tmp.$$"
  cleanup_tmp() {
    if [[ -n "${tmp_img:-}" && -e "$tmp_img" ]]; then
      rm -f -- "$tmp_img"
    fi
  }
  trap cleanup_tmp EXIT
  rm -f -- "$tmp_img"

  echo "Creating ${size} MiB FAT image: $image"
  truncate -s "${size}M" "$tmp_img"
  local fatbits=16
  if (( size >= 64 )); then
    fatbits=32
  fi
  if ! mkfs.vfat -F "$fatbits" -n STICK "$tmp_img" >/dev/null; then
    echo "Error: mkfs.vfat -F $fatbits failed." >&2
    exit 1
  fi
  mmd -i "$tmp_img" ::/files

  local count=0 abs
  for f in "${files[@]}"; do
    abs="$(readlink -f -- "$f")"
    if [[ -d "$abs" ]]; then
      mcopy -s -i "$tmp_img" "$abs" "::/files/"
    else
      mcopy -i "$tmp_img" "$abs" "::/files/"
    fi
    count=$((count + 1))
  done

  mv -f -- "$tmp_img" "$image"
  tmp_img=""
  chmod 644 "$image" 2>/dev/null || true

  if [[ $EUID -eq 0 ]] && installed_user_exists; then
    chown "$REAL_USER": "$image" || true
    if (( created_dir == 1 )); then
      chown "$REAL_USER": "$parent" 2>/dev/null || true
    elif [[ "$parent" == "/home/user/templates" ]]; then
      chown "$REAL_USER": "$parent" 2>/dev/null || true
    fi
  fi

  local bytes
  bytes="$(stat -c %s "$image")"
  echo
  echo "Built USB mass-storage image:"
  echo "  Path:       $image"
  echo "  Size:       ${size} MiB ($bytes bytes), FAT${fatbits}, label STICK"
  echo "  Copied:     $count item(s) into ::/files"
  echo "  Contents of ::/files:"
  mdir -i "$image" ::/files | sed 's/^/    /'
  echo
  local image_hint=""
  if [[ "$image" != "$DEFAULT_IMAGE" ]]; then
    image_hint=" --image $image"
  fi
  echo "Attach with: sudo usb-mass.sh attach${image_hint}"
  if [[ "$image_hint" == "" ]]; then
    echo "(default /home/user/templates/mass.img is used by stock mass.scheme)"
  fi
  echo "NOTE: attaching switches the USB gadget away from ncm-acm, which drops"
  echo "USB networking (usb0) and the serial console (ttyGS0). Use Wi-Fi SSH or"
  echo "the serial console to run attach; 'sudo usb-mass.sh detach' restores ncm-acm."
}

escape_sed_replacement() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//&/\\&}
  s=${s//|/\\|}
  printf '%s' "$s"
}

generate_patched_scheme() {
  local image_path="$1" iso_path="$2" use_cdrom="$3"
  if [[ ! -f "$MASS_SCHEME" ]]; then
    echo "Error: base scheme '$MASS_SCHEME' not found." >&2
    return 1
  fi
  if [[ "$image_path" == *'"'* || "$image_path" == *$'\n'* || "$iso_path" == *'"'* || "$iso_path" == *$'\n'* ]]; then
    echo "Error: image/ISO paths must not contain double quotes or newlines." >&2
    return 1
  fi
  local file_lines
  file_lines="$(grep -c '^[[:space:]]*file = ' "$MASS_SCHEME" || true)"
  if (( file_lines < 2 )); then
    echo "Error: unexpected format in $MASS_SCHEME (expected 2 'file =' LUN entries, found $file_lines)." >&2
    return 1
  fi

  local img_esc iso_esc
  img_esc="$(escape_sed_replacement "$image_path")"
  iso_esc="$(escape_sed_replacement "$iso_path")"

  local sed_args=(
    -e "0,/^\([[:space:]]*\)file = \".*\";/s|^\([[:space:]]*\)file = \".*\";|\1file = \"${img_esc}\";|"
  )
  if (( use_cdrom == 1 )); then
    sed_args+=(
      -e "s|^\([[:space:]]*\)file = \"\";|\1file = \"${iso_esc}\";|"
      -e "/cdrom = true;/,/}/ s/ro = false;/ro = true;/"
    )
  fi

  local tmp="${PATCHED_SCHEME}.tmp.$$"
  rm -f -- "$tmp"
  if ! sed "${sed_args[@]}" "$MASS_SCHEME" > "$tmp"; then
    rm -f -- "$tmp"
    echo "Error: sed failed while generating $PATCHED_SCHEME." >&2
    return 1
  fi

  local ok=1
  if ! grep -Fq "file = \"${image_path}\";" "$tmp"; then
    echo "Error: failed to patch LUN0 file path in $PATCHED_SCHEME." >&2
    ok=0
  fi
  if (( use_cdrom == 1 )); then
    if ! grep -Fq "file = \"${iso_path}\";" "$tmp"; then
      echo "Error: failed to patch LUN1 CD-ROM path in $PATCHED_SCHEME." >&2
      ok=0
    fi
    if ! awk '
      /cdrom = true;/ { in_cdrom = 1 }
      in_cdrom && /ro = true;/ { found = 1 }
      in_cdrom && /}/ { in_cdrom = 0 }
      END { exit(found ? 0 : 1) }
    ' "$tmp"; then
      echo "Error: failed to set ro = true on LUN1 in $PATCHED_SCHEME." >&2
      ok=0
    fi
  fi
  if (( ok == 0 )); then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 644 "$tmp"
  mv -f -- "$tmp" "$PATCHED_SCHEME"
  echo "Generated patched scheme: $PATCHED_SCHEME"
}

cmd_attach() {
  local image="" image_given=0 cdrom="" cdrom_given=0 force=0
  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --image)
        if [[ $# -lt 2 ]]; then
          echo "Error: --image requires a path." >&2
          exit 2
        fi
        image="$2"
        image_given=1
        shift 2
        continue
        ;;
      --image=*)
        image="${1#*=}"
        image_given=1
        shift
        continue
        ;;
      --cdrom)
        if [[ $# -lt 2 ]]; then
          echo "Error: --cdrom requires an ISO path." >&2
          exit 2
        fi
        cdrom="$2"
        cdrom_given=1
        shift 2
        continue
        ;;
      --cdrom=*)
        cdrom="${1#*=}"
        cdrom_given=1
        shift
        continue
        ;;
      --force|-f)
        force=1
        shift
        continue
        ;;
      --)
        shift
        if (( $# > 0 )); then
          echo "Error: unexpected argument '$1'." >&2
          exit 2
        fi
        break
        ;;
      -*)
        echo "Error: unknown option '$1'. Use 'usb-mass.sh --help'." >&2
        exit 2
        ;;
      *)
        echo "Error: unexpected argument '$1'." >&2
        exit 2
        ;;
    esac
  done

  if (( image_given == 0 )); then
    image="$DEFAULT_IMAGE"
  fi
  if [[ -z "$image" ]]; then
    echo "Error: --image path must not be empty." >&2
    exit 2
  fi
  if (( cdrom_given == 1 )) && [[ -z "$cdrom" ]]; then
    echo "Error: --cdrom path must not be empty." >&2
    exit 2
  fi

  local abs_image abs_cdrom=""
  if [[ ! -e "$image" ]]; then
    echo "Error: image file '$image' not found." >&2
    echo "Build one first, e.g.: usb-mass.sh build 256 /path/to/files" >&2
    exit 1
  fi
  abs_image="$(readlink -f -- "$image")"
  if [[ ! -f "$abs_image" || ! -r "$abs_image" ]]; then
    echo "Error: image '$abs_image' is not a readable regular file." >&2
    exit 1
  fi
  if [[ ! -s "$abs_image" ]]; then
    echo "Error: image '$abs_image' is empty." >&2
    exit 1
  fi
  if (( cdrom_given == 1 )); then
    if [[ ! -e "$cdrom" ]]; then
      echo "Error: CD-ROM ISO '$cdrom' not found." >&2
      exit 1
    fi
    abs_cdrom="$(readlink -f -- "$cdrom")"
    if [[ ! -f "$abs_cdrom" || ! -r "$abs_cdrom" ]]; then
      echo "Error: ISO '$abs_cdrom' is not a readable regular file." >&2
      exit 1
    fi
    if [[ ! -s "$abs_cdrom" ]]; then
      echo "Error: ISO '$abs_cdrom' is empty." >&2
      exit 1
    fi
    if [[ "$abs_cdrom" == "$abs_image" ]]; then
      echo "Error: --image and --cdrom point to the same file." >&2
      exit 1
    fi
  fi

  if is_ssh_over_usb && (( force == 0 )); then
    cat >&2 <<EOF
Error: refusing to attach mass storage while this SSH session runs over the USB gadget.
  SSH client: $(ssh_client_ip || true) (USB network 172.16.0.0/24)
Attaching removes the active gadget and immediately drops usb0 and this SSH session.
Connect over Wi-Fi SSH (user@$(wifi_ip_hint)) or the serial console and retry.
Use --force to override (this SSH session will die immediately).
EOF
    exit 1
  fi

  if [[ ! -f "$TOOLS_DIR/gadget.sh" ]]; then
    echo "Error: $TOOLS_DIR/gadget.sh not found." >&2
    exit 1
  fi

  local template name scheme_used
  if (( image_given == 0 && cdrom_given == 0 )); then
    if [[ ! -f "$MASS_SCHEME" ]]; then
      echo "Error: '$MASS_SCHEME' not found." >&2
      exit 1
    fi
    template="mass"
    name="mass"
    scheme_used="$MASS_SCHEME"
  else
    template="$PATCHED_TEMPLATE"
    name="$PATCHED_TEMPLATE"
    generate_patched_scheme "$abs_image" "$abs_cdrom" "$cdrom_given"
    scheme_used="$PATCHED_SCHEME"
  fi

  echo "Attaching USB mass-storage gadget (${template}.scheme as '${name}')..."
  echo "NOTE: the host sees this as a removable USB disk; no autorun is executed."
  if is_ssh_over_usb && (( force == 1 )); then
    echo "WARNING: --force over USB SSH: this SSH session will drop now." >&2
  fi

  local switch_args=(switch "$template" "$name")
  if (( force == 1 )); then
    switch_args+=(--force)
  fi
  bash "$TOOLS_DIR/gadget.sh" "${switch_args[@]}"

  echo
  echo "USB mass-storage gadget '$name' is active."
  echo "LUN settings from $scheme_used:"
  grep -n '^[[:space:]]*\(cdrom\|ro\|removable\|file\)[[:space:]]*=' "$scheme_used" | sed 's/^/  /'
  echo
  echo "Detach and restore default ncm-acm (usb0 + ttyGS0) with: sudo usb-mass.sh detach"
}

cmd_detach() {
  if (( $# > 0 )); then
    echo "Error: 'detach' takes no arguments." >&2
    return 2
  fi
  if [[ ! -f "$TOOLS_DIR/gadget.sh" ]]; then
    echo "Error: $TOOLS_DIR/gadget.sh not found." >&2
    return 1
  fi
  bash "$TOOLS_DIR/gadget.sh" restore
}

cmd_status() {
  if (( $# > 0 )); then
    echo "Error: 'status' takes no arguments." >&2
    return 2
  fi
  echo "=== Default mass-storage image ==="
  if [[ -f "$DEFAULT_IMAGE" ]]; then
    local bytes
    bytes="$(stat -c %s "$DEFAULT_IMAGE")"
    echo "  $DEFAULT_IMAGE: present, ${bytes} bytes"
  else
    echo "  $DEFAULT_IMAGE: MISSING (build with: usb-mass.sh build 256 [files...])"
  fi

  echo
  echo "=== Patched scheme ($PATCHED_SCHEME) ==="
  if [[ -f "$PATCHED_SCHEME" ]]; then
    echo "  present:"
    grep -n '^[[:space:]]*\(cdrom\|ro\|removable\|file\)[[:space:]]*=' "$PATCHED_SCHEME" | sed 's/^/    /'
    local p path
    while IFS= read -r path; do
      if [[ -z "$path" ]]; then
        continue
      fi
      if [[ -e "$path" ]]; then
        bytes="$(stat -c %s "$path" 2>/dev/null || echo "?")"
        echo "    file exists: $path (${bytes} bytes)"
      else
        echo "    file MISSING: $path"
      fi
    done < <(sed -n 's/.*file = "\(.*\)";/\1/p' "$PATCHED_SCHEME")
  else
    echo "  not present (created by 'attach --image/--cdrom')"
  fi

  echo
  echo "=== Stock mass.scheme LUN entries ==="
  if [[ -f "$MASS_SCHEME" ]]; then
    grep -n '^[[:space:]]*\(cdrom\|ro\|removable\|file\)[[:space:]]*=' "$MASS_SCHEME" | sed 's/^/  /'
  else
    echo "  $MASS_SCHEME: MISSING"
  fi

  echo
  echo "=== Active USB gadget(s) ($GADGET_ROOT) ==="
  shopt -s nullglob
  local dirs=("$GADGET_ROOT"/*)
  if (( ${#dirs[@]} == 0 )); then
    echo "  (none)"
  else
    local d gname udc funcs=() f names=()
    for d in "${dirs[@]}"; do
      if [[ ! -d "$d" ]]; then
        continue
      fi
      gname="$(basename "$d")"
      udc="$(cat "$d/UDC" 2>/dev/null || true)"
      echo "  Gadget: $gname (UDC: ${udc:-(unbound)})"
      funcs=("$d"/functions/*)
      if (( ${#funcs[@]} > 0 )); then
        names=()
        for f in "${funcs[@]}"; do
          names+=("$(basename "$f")")
        done
        echo "    Functions: ${names[*]}"
      fi
    done
  fi
}

main() {
  local cmd="${1:-help}"
  if [[ $# -gt 0 ]]; then
    shift
  fi

  case "$cmd" in
    -h|--help|help)
      usage
      exit 0
      ;;
    build)
      cmd_build "$@"
      ;;
    attach|detach|status)
      local arg
      for arg in "$@"; do
        case "$arg" in
          -h|--help)
            usage
            exit 0
            ;;
        esac
      done
      reexec_root "$cmd" "$@"
      case "$cmd" in
        attach) cmd_attach "$@" ;;
        detach) cmd_detach "$@" ;;
        status) cmd_status "$@" ;;
      esac
      ;;
    *)
      echo "Error: unknown command '$cmd'." >&2
      echo "Run 'usb-mass.sh --help' for usage." >&2
      exit 2
      ;;
  esac
}

main "$@"

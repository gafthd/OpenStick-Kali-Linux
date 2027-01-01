#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"
HID_DEV="/dev/hidg0"

usage() {
  cat <<'EOF'
hid-type.sh - type text as a USB HID keyboard via /dev/hidg0

USAGE
  hid-type.sh [--delay MS] [--file FILE | --cmd CMD | TEXT...]
              [--load] [--force] [--enter] [--help]

INPUT (choose one)
  --cmd CMD        Type CMD and press Enter automatically. CMD may contain
                   newlines. --enter is ignored for --cmd (no double Enter).
  --file FILE      Type the contents of FILE. Newlines become Enter, TABs
                   become Tab, CRLF/CR are normalized to newline.
  TEXT...          Positional arguments are joined with spaces and typed.
                   Use '--' before TEXT if it starts with '-'.

OPTIONS
  --delay MS       Inter-key delay in milliseconds (default: 15, 0 allowed).
  --enter          Append Enter after the text (ignored with --cmd).
  --load           Switch the USB gadget to 'hid' first (runs
                   'gadget.sh switch hid') and wait up to 3s for /dev/hidg0.
  --force          With --load: allow switching even if this SSH session is
                   over the USB network. The SSH session WILL die immediately,
                   but the script keeps running on the stick and finishes typing.
  -h, --help       Show this help.

SUPPORTED KEYS
  US keyboard layout: letters, digits, punctuation, space, Tab, Enter,
  Backspace (0x08), Esc (0x1b), Delete (0x7f), and ANSI/xterm escape
  sequences for arrows (ESC [ A/B/C/D), Home/End (ESC [ H/F or 1~/4~),
  Insert/Delete (ESC [ 2~/3~), PageUp/PageDown (ESC [ 5~/6~).
  Unsupported characters (e.g. non-ASCII) are skipped with a warning.

HOW IT WORKS
  Writes 8-byte boot-keyboard reports to /dev/hidg0:
    [modifier, 0, keycode, 0, 0, 0, 0, 0] followed by a release report.
  Shift is modifier 0x02. The host must be booted with a
  keyboard/console that accepts USB HID input.

CAVEATS
  * The 'hid' gadget does NOT provide usb0 NCM networking or ttyGS0 serial
    console. After switching, reach the stick over Wi-Fi SSH
    (user@<wlan0-ip> if wlan0 is up) or the serial console, or trigger this
    script locally / physically.
  * --load from an SSH session over the USB gadget is refused unless --force
    is used, because switching to hid kills that SSH connection.
  * /dev/hidg0 only exists while a HID gadget is bound; recreate/check with
    'gadget.sh status' and return with 'gadget.sh restore'.
  * Text is read from stdin or a file and passed to Python; it is never eval'd.
  * Use only on systems you own or are authorized to test.

EXAMPLES
  sudo gadget.sh switch hid              # from Wi-Fi SSH / serial console
  sudo hid-type.sh --cmd "id"
  sudo hid-type.sh --delay 30 --enter "hello world"
  sudo hid-type.sh --file payload.txt
  sudo hid-type.sh --load --force --cmd "systemctl reboot"
EOF
}

ORIG_ARGS=("$@")
delay_ms=15
press_ms=5
input_file=""
have_cmd=0
cmd_text=""
use_load=0
force=0
append_enter=0
positional=()

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --delay)
      if [[ $# -lt 2 ]]; then
        echo "Error: --delay requires a value in milliseconds." >&2
        exit 2
      fi
      delay_ms="$2"
      shift 2
      continue
      ;;
    --delay=*)
      delay_ms="${1#*=}"
      shift
      continue
      ;;
    --file)
      if [[ $# -lt 2 ]]; then
        echo "Error: --file requires a path." >&2
        exit 2
      fi
      input_file="$2"
      shift 2
      continue
      ;;
    --file=*)
      input_file="${1#*=}"
      shift
      continue
      ;;
    --cmd)
      if [[ $# -lt 2 ]]; then
        echo "Error: --cmd requires a string." >&2
        exit 2
      fi
      have_cmd=1
      cmd_text="$2"
      shift 2
      continue
      ;;
    --cmd=*)
      have_cmd=1
      cmd_text="${1#*=}"
      shift
      continue
      ;;
    --load)
      use_load=1
      shift
      continue
      ;;
    --force)
      force=1
      shift
      continue
      ;;
    --enter)
      append_enter=1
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
      echo "Error: unknown option '$1'. Use '--help' for usage." >&2
      exit 2
      ;;
    *)
      positional+=("$1")
      shift
      continue
      ;;
  esac
done

if [[ ! "$delay_ms" =~ ^[0-9]+$ ]]; then
  echo "Error: --delay must be a non-negative integer (milliseconds)." >&2
  exit 2
fi

if [[ -n "$input_file" ]] && (( have_cmd == 1 )); then
  echo "Error: use only one of --file, --cmd, or positional TEXT." >&2
  exit 2
fi
if [[ -n "$input_file" ]] && (( ${#positional[@]} > 0 )); then
  echo "Error: use only one of --file, --cmd, or positional TEXT." >&2
  exit 2
fi
if (( have_cmd == 1 )) && (( ${#positional[@]} > 0 )); then
  echo "Error: use only one of --file, --cmd, or positional TEXT." >&2
  exit 2
fi
if [[ -z "$input_file" ]] && (( have_cmd == 0 )) && (( ${#positional[@]} == 0 )); then
  echo "Error: no text given. Use --cmd, --file, or positional TEXT." >&2
  echo "Run 'hid-type.sh --help' for usage." >&2
  exit 2
fi

# Root is required to write /dev/hidg0 and to switch gadgets.
if [[ $EUID -ne 0 ]]; then
  ssh_conn="${STICK_SSH_CONNECTION:-${SSH_CONNECTION:-}}"
  ssh_client="${STICK_SSH_CLIENT:-${SSH_CLIENT:-}}"
  exec sudo -- /usr/bin/env \
    "STICK_SSH_CONNECTION=$ssh_conn" \
    "STICK_SSH_CLIENT=$ssh_client" \
    "$SCRIPT_PATH" "${ORIG_ARGS[@]}"
fi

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

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required." >&2
  echo "Install it with: sudo apt-get update && sudo apt-get install -y --no-install-recommends python3" >&2
  exit 1
fi

# Prepare payload for --cmd / positional TEXT. --file is read directly by Python.
payload=""
if [[ -z "$input_file" ]]; then
  if (( have_cmd == 1 )); then
    payload="${cmd_text}"$'\n'
  else
    payload="${positional[*]}"
    if (( append_enter == 1 )); then
      payload+=$'\n'
    fi
  fi
  if [[ -z "$payload" ]]; then
    echo "Error: no text to type." >&2
    exit 2
  fi
else
  if [[ ! -f "$input_file" ]]; then
    echo "Error: input file '$input_file' not found or not a regular file." >&2
    exit 1
  fi
  if [[ ! -r "$input_file" ]]; then
    echo "Error: input file '$input_file' is not readable." >&2
    exit 1
  fi
  if [[ ! -s "$input_file" ]]; then
    echo "Error: input file '$input_file' is empty." >&2
    exit 1
  fi
fi

if (( use_load == 1 )); then
  if is_ssh_over_usb && (( force == 0 )); then
    cat >&2 <<EOF
Error: --load would switch the USB gadget to 'hid', which kills this SSH session.
  SSH client: $(ssh_client_ip || true) (USB network 172.16.0.0/24)
Switching away from ncm-acm removes usb0 and ttyGS0 before any keys can be typed.
Connect over Wi-Fi SSH (user@$(wifi_ip_hint)) or the serial console and retry.
Use --force to override (this SSH session will die; typing continues on the stick).
EOF
    exit 1
  fi
  if [[ ! -f "$TOOLS_DIR/gadget.sh" ]]; then
    echo "Error: $TOOLS_DIR/gadget.sh not found (needed for --load)." >&2
    exit 1
  fi
  echo "Loading HID gadget via gadget.sh switch hid ..."
  load_args=(switch hid)
  if (( force == 1 )); then
    load_args+=(--force)
  fi
  bash "$TOOLS_DIR/gadget.sh" "${load_args[@]}"
fi

if (( use_load == 1 )); then
  for _ in $(seq 1 30); do
    if [[ -c "$HID_DEV" ]]; then
      break
    fi
    sleep 0.1
  done
fi

if [[ ! -e "$HID_DEV" ]]; then
  if (( use_load == 1 )); then
    echo "Error: $HID_DEV did not appear within 3s after loading the HID gadget." >&2
    echo "Check 'gadget.sh status' and 'dmesg | tail'." >&2
  else
    cat >&2 <<EOF
Error: $HID_DEV not found; the active gadget does not provide a HID keyboard.
Switch to the HID gadget first:
  sudo gadget.sh switch hid
(or rerun this script with --load).
WARNING: switching away from ncm-acm drops usb0 USB networking and the ttyGS0
serial console. Run it from Wi-Fi SSH (user@$(wifi_ip_hint)) or the serial console.
EOF
  fi
  exit 1
fi

if [[ ! -c "$HID_DEV" ]]; then
  echo "Error: $HID_DEV is not a character device." >&2
  exit 1
fi
if [[ ! -w "$HID_DEV" ]]; then
  echo "Error: $HID_DEV is not writable by root." >&2
  exit 1
fi

PYCODE="$(cat <<'PY'
import sys
import time

dev_path = sys.argv[1]
delay_ms = int(sys.argv[2])
press_ms = int(sys.argv[3])

KEYMAP = {
    ' ': (0, 0x2C),
    '\n': (0, 0x28),
    '\t': (0, 0x2B),
    '\b': (0, 0x2A),
    '\x7f': (0, 0x4C),
}
for i in range(26):
    KEYMAP[chr(ord('a') + i)] = (0, 0x04 + i)
    KEYMAP[chr(ord('A') + i)] = (0x02, 0x04 + i)
for i, ch in enumerate("1234567890"):
    KEYMAP[ch] = (0, 0x1E + i)
for i, ch in enumerate("!@#$%^&*()"):
    KEYMAP[ch] = (0x02, 0x1E + i)
for base, shifted, usage in [
    ('-', '_', 0x2D),
    ('=', '+', 0x2E),
    ('[', '{', 0x2F),
    (']', '}', 0x30),
    ('\\', '|', 0x31),
    (';', ':', 0x33),
    ("'", '"', 0x34),
    ('`', '~', 0x35),
    (',', '<', 0x36),
    ('.', '>', 0x37),
    ('/', '?', 0x38),
]:
    KEYMAP[base] = (0, usage)
    KEYMAP[shifted] = (0x02, usage)

SEQ = {
    '\x1b[A': 0x52,  # Up
    '\x1b[B': 0x51,  # Down
    '\x1b[C': 0x4F,  # Right
    '\x1b[D': 0x50,  # Left
    '\x1b[H': 0x4A,  # Home
    '\x1b[1~': 0x4A,
    '\x1b[F': 0x4D,  # End
    '\x1b[4~': 0x4D,
    '\x1b[2~': 0x49,  # Insert
    '\x1b[3~': 0x4C,  # Delete
    '\x1b[5~': 0x4B,  # PageUp
    '\x1b[6~': 0x4E,  # PageDown
}

data = sys.stdin.buffer.read().decode('utf-8', errors='replace')
data = data.replace('\r\n', '\n').replace('\r', '\n')

keys = []
skipped = []
i = 0
n = len(data)
while i < n:
    ch = data[i]
    if ch == '\x1b':
        matched = False
        for seq, usage in SEQ.items():
            if data.startswith(seq, i):
                keys.append((0, usage))
                i += len(seq)
                matched = True
                break
        if matched:
            continue
        keys.append((0, 0x29))  # Esc
        i += 1
        continue
    if ch in KEYMAP:
        keys.append(KEYMAP[ch])
    else:
        skipped.append(ch)
    i += 1

if not keys:
    for ch in skipped:
        sys.stderr.write("Warning: skipping unsupported character %r (U+%04X)\n" % (ch, ord(ch)))
    if skipped:
        sys.exit(1)
    sys.stderr.write("Error: no keys to type.\n")
    sys.exit(1)

delay = delay_ms / 1000.0
press = press_ms / 1000.0

def report(mod, key):
    return bytes((mod, 0, key, 0, 0, 0, 0, 0))

with open(dev_path, 'wb', buffering=0) as hid:
    for idx, (mod, key) in enumerate(keys):
        if idx > 0 and delay > 0:
            time.sleep(delay)
        hid.write(report(mod, key))
        if press > 0:
            time.sleep(press)
        hid.write(b'\x00' * 8)

for ch in skipped:
    sys.stderr.write("Warning: skipping unsupported character %r (U+%04X)\n" % (ch, ord(ch)))

print("Typed %d key(s) to %s (inter-key delay %d ms, skipped %d character(s))." % (
    len(keys), dev_path, delay_ms, len(skipped)))
PY
)"

if [[ -n "$input_file" ]]; then
  python3 -c "$PYCODE" "$HID_DEV" "$delay_ms" "$press_ms" < "$input_file"
else
  printf '%s' "$payload" | python3 -c "$PYCODE" "$HID_DEV" "$delay_ms" "$press_ms"
fi

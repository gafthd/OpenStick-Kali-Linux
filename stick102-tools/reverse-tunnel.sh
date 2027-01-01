#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

SCRIPT_PATH="$(readlink -f "$0")"
TOOLS_DIR="$(dirname "$SCRIPT_PATH")"
LOG_DIR="$TOOLS_DIR/logs"

CONF="/etc/stick-tunnel.conf"
RUNNER="/usr/local/sbin/stick-reverse-tunnel-run"
UNIT="/etc/systemd/system/stick-reverse-tunnel.service"
SERVICE="stick-reverse-tunnel.service"

usage() {
  cat <<'EOF'
reverse-tunnel.sh - persistent reverse SSH tunnel from the stick to a VPS
                    (for authorized remote support / Wi-Fi access)

USAGE
  reverse-tunnel.sh setup --vps HOST --user USER [--vps-port 22]
                          [--remote-port 2222] [--key PATH] [--awg CONF]
  reverse-tunnel.sh start
  reverse-tunnel.sh stop
  reverse-tunnel.sh restart
  reverse-tunnel.sh enable          # start now + enable at boot
  reverse-tunnel.sh disable         # stop + disable at boot
  reverse-tunnel.sh status
  reverse-tunnel.sh logs [N]        # last N journal lines (default 50)
  reverse-tunnel.sh uninstall       # stop/disable + remove unit/runner/config
  reverse-tunnel.sh --help

WHAT IT DOES
  The stick runs a systemd service that connects OUT to VPS as VPS_USER using
  dbclient (dropbear client, installed by default; no ssh/scp on the stick)
  or OpenSSH ssh if installed. It forwards:
      VPS 127.0.0.1:<remote-port>  -->  stick 127.0.0.1:22 (dropbear sshd)
  so the operator can reach the stick's sshd through the VPS loopback.
  The listening socket is bound to 127.0.0.1 on the VPS by default, NOT public.

SETUP OPTIONS
  --vps HOST        VPS hostname or IP (required).
  --user USER       SSH login user on the VPS (required).
  --vps-port PORT   VPS SSH port (default 22).
  --remote-port P   Port on VPS 127.0.0.1 for the forwarded stick sshd
                    (default 2222).
  --key PATH        Private key path on the stick. Auto-detected if omitted:
                      OpenSSH ssh present: ~/.ssh/id_ed25519, id_rsa, id_dropbear
                      dbclient only:      ~/.ssh/id_dropbear
                    (~ is the real login user's home, normally /home/user).
  --awg CONF        Optional AmneziaWG config file. If given, the unit gets
                    ExecStartPre=-/usr/bin/awg-quick up ${AWG_CONF} so the
                    tunnel comes up over the AWG interface. Interface is left
                    up when the tunnel stops.
  -h, --help        Show this help.

FILES WRITTEN BY setup (all root-owned)
  /etc/stick-tunnel.conf                         mode 600, KEY='value'
  /usr/local/sbin/stick-reverse-tunnel-run       mode 755, client selector
  /etc/systemd/system/stick-reverse-tunnel.service

KEYS AND AUTHENTICATION
  * The stick needs a private key whose public key is in the VPS user's
    ~/.ssh/authorized_keys (mode 600 ~/.ssh, 700 dir recommended).
  * If no key file exists, setup still writes the config but warns loudly;
    the service will fail authentication until the key is placed.
  * Generate a keypair on the workstation and copy the private key to the
    stick, e.g. /home/user/.ssh/id_dropbear (or id_ed25519 for OpenSSH ssh),
    owned by user with mode 600. Append the .pub to VPS authorized_keys.
  * On the stick ssh-keygen is usually present; if not, install openssh-client:
      sudo apt-get update && sudo apt-get install -y --no-install-recommends openssh-client
    Example on the stick:
      sudo -u user ssh-keygen -t ed25519 -f /home/user/.ssh/id_dropbear -N ''
      cat /home/user/.ssh/id_dropbear.pub    # add to VPS authorized_keys
    dbclient normally reads Dropbear-format keys; if it rejects an OpenSSH
    private key, convert it with 'dropbearconvert openssh dropbear' on a
    machine that has it (OpenSSH ssh client on the stick reads OpenSSH keys).
  * dbclient is invoked with -y (auto-accept an unknown VPS host key) and
    -K 30 keepalive. '-y -y' would disable host key checking completely;
    verify the VPS host key/fingerprint if MITM is a concern.
  * VPS requirements: sshd reachable from the stick, key auth enabled,
    AllowTcpForwarding yes (default), and the VPS user's authorized_keys
    containing the stick public key. No GatewayPorts needed for 127.0.0.1 bind.

OPERATOR-SIDE USAGE (after 'enable' and the stick has Internet connectivity)
  On the VPS:
      ssh -p 2222 user@127.0.0.1
  From the workstation through the VPS:
      ssh -J VPS_USER@VPS -p 2222 user@127.0.0.1
  (If you changed --remote-port, use that port instead of 2222.)
  Check the tunnel is up on the stick with: sudo reverse-tunnel.sh status
  and on the VPS with: ss -ltnp | grep 127.0.0.1

COMMANDS
  setup     Write config/runner/unit and run systemctl daemon-reload.
            Does NOT enable/start automatically.
  start     systemctl start stick-reverse-tunnel (needs setup).
  stop      systemctl stop stick-reverse-tunnel.
  restart   systemctl restart stick-reverse-tunnel (needs setup).
  enable    systemctl enable --now stick-reverse-tunnel (needs setup).
  disable   systemctl disable --now stick-reverse-tunnel.
  status    Show config summary (no key contents), systemd status, awg state
            and interface list. Exits with systemctl status code.
  logs [N]  journalctl -u stick-reverse-tunnel -n N --no-pager.
  uninstall Stop/disable and remove unit, runner and /etc/stick-tunnel.conf.

CAVEATS
  * Exposing a tunnel to a VPS means anyone with access to that VPS/port can
    attempt SSH login to the stick; use strong credentials/keys on the stick
    and restrict VPS access. Bind stays on 127.0.0.1 unless you edit it.
  * AWG is only brought up (best-effort) before the tunnel; if awg-quick fails
    the service still starts. Verify with 'awg show'.
  * Restart=always with RestartSec=10; if the key is missing or the VPS is
    unreachable the service will keep retrying every ~10s (check 'logs').
  * Settings changes require re-running setup (and restart if enabled).
  * Use only on systems you own or are authorized to test.

EXAMPLES
  sudo reverse-tunnel.sh setup --vps vps.example.com --user sticktunnel \
       --remote-port 2222 --key /home/user/.ssh/id_dropbear
  sudo reverse-tunnel.sh setup --vps 203.0.113.10 --user tunnel \
       --awg /etc/amnezia/amneziawg/awg0.conf
  sudo reverse-tunnel.sh enable
  sudo reverse-tunnel.sh status
  sudo reverse-tunnel.sh logs 100
  sudo reverse-tunnel.sh uninstall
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

config_missing_error() {
  echo "Error: tunnel is not configured ($CONF not found)." >&2
  echo "Run: sudo reverse-tunnel.sh setup --vps HOST --user USER [--key PATH] [--awg CONF]" >&2
}

require_systemctl() {
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: systemctl not found." >&2
    return 1
  fi
}

validate_port() {
  local value="$1" label="$2"
  if [[ ! "$value" =~ ^[0-9]+$ ]]; then
    echo "Error: $label must be a number between 1 and 65535 (got '$value')." >&2
    return 1
  fi
  local n=$((10#$value))
  if (( n < 1 || n > 65535 )); then
    echo "Error: $label must be between 1 and 65535 (got '$value')." >&2
    return 1
  fi
  printf '%s' "$n"
}

validate_host() {
  local h="$1"
  if [[ ! "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]]; then
    echo "Error: invalid VPS host '$h' (use hostname, IPv4 or IPv6; no spaces/quotes)." >&2
    return 1
  fi
}

validate_user() {
  local u="$1"
  if [[ ! "$u" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]]; then
    echo "Error: invalid VPS user '$u'." >&2
    return 1
  fi
}

validate_conf_value() {
  local value="$1" label="$2"
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    echo "Error: $label must not contain newlines." >&2
    return 1
  fi
  if [[ "$value" == *"'"* ]]; then
    echo "Error: $label must not contain single quotes." >&2
    return 1
  fi
}

write_config() {
  local vps="$1" vps_user="$2" vps_port="$3" remote_port="$4" key_path="$5" awg_conf="$6"
  local tmp="${CONF}.tmp.$$"
  (
    umask 077
    {
      echo "# Generated by reverse-tunnel.sh"
      echo "VPS='$vps'"
      echo "VPS_USER='$vps_user'"
      echo "VPS_PORT='$vps_port'"
      echo "REMOTE_PORT='$remote_port'"
      echo "KEY_PATH='$key_path'"
      echo "AWG_CONF='$awg_conf'"
    } > "$tmp"
  )
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$CONF"
}

write_runner() {
  local tmp="${RUNNER}.tmp.$$"
  mkdir -p "$(dirname -- "$RUNNER")"
  cat > "$tmp" <<'RUNNER_EOF'
#!/bin/bash
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

CONF="/etc/stick-tunnel.conf"
if [[ ! -r "$CONF" ]]; then
  echo "stick-reverse-tunnel: missing or unreadable $CONF" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
. "$CONF"
set +a

: "${VPS:?VPS is not set in /etc/stick-tunnel.conf}"
: "${VPS_USER:?VPS_USER is not set in /etc/stick-tunnel.conf}"
VPS_PORT="${VPS_PORT:-22}"
REMOTE_PORT="${REMOTE_PORT:-2222}"
KEY_PATH="${KEY_PATH:-}"
AWG_CONF="${AWG_CONF:-}"

case "$VPS_PORT" in
  ''|*[!0-9]*) echo "stick-reverse-tunnel: invalid VPS_PORT '$VPS_PORT'" >&2; exit 1 ;;
esac
case "$REMOTE_PORT" in
  ''|*[!0-9]*) echo "stick-reverse-tunnel: invalid REMOTE_PORT '$REMOTE_PORT'" >&2; exit 1 ;;
esac

forward="127.0.0.1:${REMOTE_PORT}:127.0.0.1:22"

if command -v ssh >/dev/null 2>&1; then
  args=(
    -N -T
    -o BatchMode=yes
    -o ServerAliveInterval=30
    -o ServerAliveCountMax=3
    -o ExitOnForwardFailure=yes
    -o StrictHostKeyChecking=accept-new
    -p "$VPS_PORT"
    -R "$forward"
  )
  if [[ -n "$KEY_PATH" ]]; then
    args+=(-i "$KEY_PATH")
  fi
  exec ssh "${args[@]}" "${VPS_USER}@${VPS}"
elif command -v dbclient >/dev/null 2>&1; then
  args=(-N -T -y -K 30 -p "$VPS_PORT" -R "$forward")
  if [[ -n "$KEY_PATH" ]]; then
    args+=(-i "$KEY_PATH")
  fi
  args+=(-l "$VPS_USER" "$VPS")
  exec dbclient "${args[@]}"
else
  echo "stick-reverse-tunnel: neither ssh nor dbclient is installed" >&2
  exit 1
fi
RUNNER_EOF
  chmod 755 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$RUNNER"
}

write_unit() {
  local awg_conf="$1"
  local tmp="${UNIT}.tmp.$$"
  {
    echo "[Unit]"
    echo "Description=Persistent reverse SSH tunnel to VPS (stick-reverse-tunnel)"
    echo "After=network-online.target"
    echo "Wants=network-online.target"
    echo
    echo "[Service]"
    echo "Type=simple"
    echo "EnvironmentFile=$CONF"
    if [[ -n "$awg_conf" ]]; then
      echo 'ExecStartPre=-/usr/bin/awg-quick up ${AWG_CONF}'
    fi
    echo "ExecStart=$RUNNER"
    echo "Restart=always"
    echo "RestartSec=10"
    echo
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } > "$tmp"
  chmod 644 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$UNIT"
}

cmd_setup() {
  local vps="" vps_user="" vps_port="22" remote_port="2222" key_path="" awg_conf=""
  local have_vps=0 have_user=0

  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --vps)
        if [[ $# -lt 2 ]]; then echo "Error: --vps requires a value." >&2; exit 2; fi
        vps="$2"; have_vps=1; shift 2; continue ;;
      --vps=*)
        vps="${1#*=}"; have_vps=1; shift; continue ;;
      --user)
        if [[ $# -lt 2 ]]; then echo "Error: --user requires a value." >&2; exit 2; fi
        vps_user="$2"; have_user=1; shift 2; continue ;;
      --user=*)
        vps_user="${1#*=}"; have_user=1; shift; continue ;;
      --vps-port)
        if [[ $# -lt 2 ]]; then echo "Error: --vps-port requires a value." >&2; exit 2; fi
        vps_port="$2"; shift 2; continue ;;
      --vps-port=*)
        vps_port="${1#*=}"; shift; continue ;;
      --remote-port)
        if [[ $# -lt 2 ]]; then echo "Error: --remote-port requires a value." >&2; exit 2; fi
        remote_port="$2"; shift 2; continue ;;
      --remote-port=*)
        remote_port="${1#*=}"; shift; continue ;;
      --key)
        if [[ $# -lt 2 ]]; then echo "Error: --key requires a path." >&2; exit 2; fi
        key_path="$2"; shift 2; continue ;;
      --key=*)
        key_path="${1#*=}"; shift; continue ;;
      --awg)
        if [[ $# -lt 2 ]]; then echo "Error: --awg requires a config path." >&2; exit 2; fi
        awg_conf="$2"; shift 2; continue ;;
      --awg=*)
        awg_conf="${1#*=}"; shift; continue ;;
      --)
        shift
        if (( $# > 0 )); then echo "Error: unexpected argument '$1'." >&2; exit 2; fi
        break ;;
      -*)
        echo "Error: unknown option '$1'. Use 'reverse-tunnel.sh --help'." >&2
        exit 2 ;;
      *)
        echo "Error: unexpected argument '$1'." >&2
        exit 2 ;;
    esac
  done

  if (( have_vps == 0 )) || [[ -z "$vps" ]]; then
    echo "Error: --vps HOST is required." >&2
    echo "Run 'reverse-tunnel.sh --help' for usage." >&2
    exit 2
  fi
  if (( have_user == 0 )) || [[ -z "$vps_user" ]]; then
    echo "Error: --user USER (VPS login user) is required." >&2
    echo "Run 'reverse-tunnel.sh --help' for usage." >&2
    exit 2
  fi

  validate_host "$vps"
  validate_user "$vps_user"
  vps_port="$(validate_port "$vps_port" "--vps-port")"
  remote_port="$(validate_port "$remote_port" "--remote-port")"

  if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: systemctl not found." >&2
    exit 1
  fi

  # Key handling
  local key_missing=0
  if [[ -n "$key_path" ]]; then
    validate_conf_value "$key_path" "--key"
    if [[ ! -e "$key_path" ]]; then
      echo "Error: private key '$key_path' does not exist." >&2
      exit 1
    fi
    if [[ ! -f "$key_path" || ! -r "$key_path" ]]; then
      echo "Error: private key '$key_path' is not a readable regular file." >&2
      exit 1
    fi
    key_path="$(readlink -f -- "$key_path")"
    local kperm
    kperm="$(stat -c '%a' "$key_path" 2>/dev/null || echo '?')"
    if [[ "$kperm" != "600" && "$kperm" != "400" ]]; then
      echo "Warning: key '$key_path' has mode $kperm; recommended 'chmod 600'." >&2
    fi
  else
    local client="" c
    if command -v ssh >/dev/null 2>&1; then
      client="ssh"
    elif command -v dbclient >/dev/null 2>&1; then
      client="dbclient"
    fi
    local candidates=()
    if [[ "$client" == "ssh" ]]; then
      candidates=(
        "$REAL_HOME/.ssh/id_ed25519"
        "$REAL_HOME/.ssh/id_rsa"
        "$REAL_HOME/.ssh/id_dropbear"
      )
    else
      candidates=(
        "$REAL_HOME/.ssh/id_dropbear"
        "$REAL_HOME/.ssh/id_ed25519"
        "$REAL_HOME/.ssh/id_rsa"
      )
    fi
    for c in "${candidates[@]}"; do
      if [[ -f "$c" && -r "$c" ]]; then
        key_path="$c"
        break
      fi
    done
    if [[ -z "$key_path" ]]; then
      if [[ "$client" == "ssh" ]]; then
        key_path="$REAL_HOME/.ssh/id_ed25519"
      else
        key_path="$REAL_HOME/.ssh/id_dropbear"
      fi
      key_missing=1
    fi
  fi
  validate_conf_value "$key_path" "key path"

  # AWG handling
  if [[ -n "$awg_conf" ]]; then
    validate_conf_value "$awg_conf" "--awg"
    if [[ -e "$awg_conf" ]]; then
      awg_conf="$(readlink -f -- "$awg_conf")"
    else
      echo "Warning: AmneziaWG config '$awg_conf' not found yet; the tunnel may fail until it exists." >&2
    fi
    if [[ ! -x /usr/bin/awg-quick ]]; then
      echo "Warning: /usr/bin/awg-quick not found; ExecStartPre awg-quick step will fail (ignored)." >&2
    fi
  fi

  if [[ -z "$(command -v ssh 2>/dev/null || true)" && -z "$(command -v dbclient 2>/dev/null || true)" ]]; then
    echo "Warning: neither 'ssh' nor 'dbclient' is installed on the stick." >&2
    echo "         Install OpenSSH client: sudo apt-get update && sudo apt-get install -y --no-install-recommends openssh-client" >&2
  fi

  write_config "$vps" "$vps_user" "$vps_port" "$remote_port" "$key_path" "$awg_conf"
  write_runner
  write_unit "$awg_conf"
  if ! systemctl daemon-reload; then
    echo "Error: 'systemctl daemon-reload' failed." >&2
    exit 1
  fi

  if (( key_missing == 1 )); then
    cat >&2 <<EOF

WARNING: no SSH private key found. Configured KEY_PATH is:
  $key_path
The tunnel service will FAIL authentication until a private key exists there.
Generate a keypair on your workstation and copy the private key to the stick
(e.g. /home/user/.ssh/id_dropbear or /home/user/.ssh/id_ed25519), chmod 600,
owned by 'user'. Append the matching .pub key to VPS_USER@VPS ~/.ssh/authorized_keys.
On the stick you can also try:
  sudo -u $REAL_USER ssh-keygen -t ed25519 -f '$key_path' -N ''
  sudo -u $REAL_USER cat '${key_path}.pub'   # add this line to VPS authorized_keys
(or install openssh-client if ssh-keygen is missing).
EOF
  fi

  echo
  echo "Reverse tunnel setup complete."
  echo "  Config:  $CONF (mode 600)"
  echo "  Runner:  $RUNNER"
  echo "  Unit:    $UNIT"
  echo "  VPS:     ${vps_user}@${vps}:${vps_port}"
  echo "  Forward: VPS 127.0.0.1:${remote_port} -> stick 127.0.0.1:22"
  echo "  Key:     $key_path $([[ $key_missing -eq 1 ]] && echo '(MISSING!)' || echo '(present)')"
  echo "  AWG:     ${awg_conf:-none}"
  echo
  echo "Next steps:"
  echo "  sudo reverse-tunnel.sh enable    # enable at boot and start now"
  echo "  sudo reverse-tunnel.sh status"
  echo "  sudo reverse-tunnel.sh logs 50"
  echo "Operator side (on VPS): ssh -p ${remote_port} user@127.0.0.1"
}

cmd_setup_missing() {
  config_missing_error
  return 1
}

cmd_start() {
  if (( $# > 0 )); then
    echo "Error: 'start' takes no arguments." >&2
    return 2
  fi
  require_systemctl
  if [[ ! -f "$CONF" ]]; then
    cmd_setup_missing
    return 1
  fi
  if [[ ! -x "$RUNNER" ]]; then
    echo "Error: runner '$RUNNER' missing. Re-run 'reverse-tunnel.sh setup ...'." >&2
    return 1
  fi
  if ! systemctl start "$SERVICE"; then
    echo "Error: failed to start $SERVICE. Check 'reverse-tunnel.sh status' and 'logs'." >&2
    return 1
  fi
  echo "Started $SERVICE. Verify with: sudo reverse-tunnel.sh status"
}

cmd_stop() {
  if (( $# > 0 )); then
    echo "Error: 'stop' takes no arguments." >&2
    return 2
  fi
  require_systemctl
  if ! systemctl stop "$SERVICE"; then
    echo "Error: failed to stop $SERVICE." >&2
    return 1
  fi
  echo "Stopped $SERVICE."
}

cmd_restart() {
  if (( $# > 0 )); then
    echo "Error: 'restart' takes no arguments." >&2
    return 2
  fi
  require_systemctl
  if [[ ! -f "$CONF" ]]; then
    cmd_setup_missing
    return 1
  fi
  if [[ ! -x "$RUNNER" ]]; then
    echo "Error: runner '$RUNNER' missing. Re-run 'reverse-tunnel.sh setup ...'." >&2
    return 1
  fi
  if ! systemctl restart "$SERVICE"; then
    echo "Error: failed to restart $SERVICE. Check 'reverse-tunnel.sh status' and 'logs'." >&2
    return 1
  fi
  echo "Restarted $SERVICE."
}

cmd_enable() {
  if (( $# > 0 )); then
    echo "Error: 'enable' takes no arguments." >&2
    return 2
  fi
  require_systemctl
  if [[ ! -f "$CONF" || ! -x "$RUNNER" || ! -f "$UNIT" ]]; then
    echo "Error: reverse tunnel setup is incomplete (need $CONF, $RUNNER and $UNIT)." >&2
    echo "Run: sudo reverse-tunnel.sh setup --vps HOST --user USER" >&2
    return 1
  fi
  if ! systemctl enable --now "$SERVICE"; then
    echo "Error: failed to enable/start $SERVICE. Check 'reverse-tunnel.sh status' and 'logs'." >&2
    return 1
  fi
  echo "Enabled and started $SERVICE (will start at boot)."
  echo "Verify with: sudo reverse-tunnel.sh status"
}

cmd_disable() {
  if (( $# > 0 )); then
    echo "Error: 'disable' takes no arguments." >&2
    return 2
  fi
  require_systemctl
  if [[ ! -f "$UNIT" ]]; then
    echo "Unit $UNIT not present; nothing to disable."
    return 0
  fi
  if ! systemctl disable --now "$SERVICE"; then
    echo "Error: failed to disable/stop $SERVICE." >&2
    return 1
  fi
  echo "Disabled and stopped $SERVICE."
}

cmd_status() {
  if (( $# > 0 )); then
    echo "Error: 'status' takes no arguments." >&2
    return 2
  fi
  if [[ ! -f "$CONF" ]]; then
    cmd_setup_missing
    return 1
  fi

  local VPS="" VPS_USER="" VPS_PORT="" REMOTE_PORT="" KEY_PATH="" AWG_CONF=""
  # shellcheck disable=SC1090
  source "$CONF"

  echo "=== Reverse tunnel config ($CONF) ==="
  echo "  VPS:          ${VPS_USER:-?}@${VPS:-?}:${VPS_PORT:-?}"
  echo "  Forward:      VPS 127.0.0.1:${REMOTE_PORT:-?} -> stick 127.0.0.1:22"
  local key_state="missing"
  if [[ -n "${KEY_PATH:-}" && -f "$KEY_PATH" ]]; then
    local kperm
    kperm="$(stat -c '%a' "$KEY_PATH" 2>/dev/null || echo '?')"
    key_state="present (mode $kperm)"
  fi
  echo "  Key:          ${KEY_PATH:-(empty)} [$key_state]"
  if [[ -n "${AWG_CONF:-}" ]]; then
    local awg_state="missing"
    if [[ -f "$AWG_CONF" ]]; then awg_state="present"; fi
    echo "  AWG config:   $AWG_CONF [$awg_state]"
  else
    echo "  AWG config:   none"
  fi
  echo "  Client:       $(command -v ssh 2>/dev/null || command -v dbclient 2>/dev/null || echo 'NONE (install openssh-client or dbclient)')"

  local st=0
  if command -v systemctl >/dev/null 2>&1; then
    echo
    echo "=== systemd status ($SERVICE) ==="
    systemctl --no-pager --full status "$SERVICE" || st=$?
  else
    echo "Error: systemctl not found." >&2
    st=1
  fi

  echo
  echo "=== AmneziaWG state ==="
  if command -v awg >/dev/null 2>&1; then
    local awg_out=""
    awg_out="$(awg show 2>&1 || true)"
    if [[ -n "$awg_out" ]]; then
      printf '%s\n' "$awg_out" | sed -n '1,30s/^/  /p'
    else
      echo "  (no output from 'awg show')"
    fi
  else
    echo "  awg not installed / not in PATH"
  fi

  echo
  echo "=== Network interfaces ==="
  if command -v ip >/dev/null 2>&1; then
    ip -br addr | sed 's/^/  /'
  else
    echo "  ip command not found"
  fi

  return "$st"
}

cmd_logs() {
  local lines="50"
  if (( $# > 1 )); then
    echo "Usage: reverse-tunnel.sh logs [N]" >&2
    return 2
  fi
  if (( $# == 1 )); then
    lines="$1"
    if [[ ! "$lines" =~ ^[0-9]+$ ]] || (( 10#$lines < 1 )); then
      echo "Error: N must be a positive integer (got '$lines')." >&2
      return 2
    fi
    lines=$((10#$lines))
  fi
  if ! command -v journalctl >/dev/null 2>&1; then
    echo "Error: journalctl not found." >&2
    return 1
  fi
  journalctl -u "$SERVICE" -n "$lines" --no-pager
}

cmd_uninstall() {
  if (( $# > 0 )); then
    echo "Error: 'uninstall' takes no arguments." >&2
    return 2
  fi
  if command -v systemctl >/dev/null 2>&1; then
    echo "Stopping and disabling $SERVICE (if present)..."
    systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
  fi
  local f
  for f in "$UNIT" "$RUNNER" "$CONF"; do
    if [[ -e "$f" ]]; then
      rm -f -- "$f"
      echo "Removed $f"
    else
      echo "Not present: $f"
    fi
  done
  if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl daemon-reload; then
      echo "Warning: systemctl daemon-reload failed." >&2
    fi
  fi
  echo "Reverse tunnel uninstalled."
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
    setup|start|stop|restart|enable|disable|status|logs|uninstall)
      require_root "$cmd" "$@"
      case "$cmd" in
        setup)     cmd_setup "$@" ;;
        start)     cmd_start "$@" ;;
        stop)      cmd_stop "$@" ;;
        restart)   cmd_restart "$@" ;;
        enable)    cmd_enable "$@" ;;
        disable)   cmd_disable "$@" ;;
        status)    cmd_status "$@" ;;
        logs)      cmd_logs "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
      esac
      ;;
    *)
      echo "Error: unknown command '$cmd'." >&2
      echo "Run 'reverse-tunnel.sh --help' for usage." >&2
      exit 2
      ;;
  esac
}

main "$@"

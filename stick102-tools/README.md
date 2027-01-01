# Kali OpenStick — helper script toolkit

Optional helper scripts for the lean JZ02_V30 Kali Rolling arm64 image
(MSM8916, 4× Cortex-A53, 469 MiB RAM, ~2.9 GiB free eMMC). The stick has a
single 2.4 GHz `wcn36xx` radio, a USB gadget port (NCM network + CDC ACM
serial) and Wi-Fi station uplink. There is **no LTE modem stack**, no 5 GHz,
and **no frame injection**.

The base image ships no penetration-testing tools and no Python 3; these
scripts are **not preinstalled**. Copy this directory to `/home/user/tools/`
and run `install-toolkit.sh` (or `kali-tools <package>`) on the stick to add
what you need.

The scripts live in `/home/user/tools/` and are symlinked into
`/usr/local/bin/` without the `.sh` suffix (for example `wifi-scan`,
`evil-twin`, `capture`). Run them by name; most re-exec themselves with `sudo`
when they need root. Runtime logs, captures and state files go to
`/home/user/tools/logs/`.

> **Default credentials are unsafe in the field:** login `user:1` and
> passwordless `sudo` (root login is disabled over SSH). Change the password
> before using the stick on any untrusted network (`passwd`, and review
> `/etc/sudoers.d/`). Do not leave the default Wi-Fi password or this README's
> examples on a production device.

## Quick status and control

```sh
toolkit-status                 # read-only device / tools / running-state summary
net-ctl.sh status              # Wi-Fi, USB, LTE, br0, wlan0 and NM summary
gadget list                    # available and active USB gadget templates
wifi-scan                      # passive 2.4 GHz AP survey
rogue-ap-detect baseline       # save a trusted-environment baseline
rogue-ap-detect check          # compare against the baseline
```

Base networking is controlled by `/usr/local/bin/net-ctl.sh` (state in
`/etc/net-ctl.conf`, mode 0600). The normal configuration is `WIFI_MODE='sta'`
(Wi-Fi uplink) and `USB_MODE='lan'` (USB + AP clients on `br0`, `172.16.0.1/24`).
If Wi-Fi is up, `wlan0` normally has an address in the upstream subnet.

## Script reference

Every script supports `--help`; use that for exact options. Scripts are listed
under their `/usr/local/bin` names.

### Wi-Fi survey, monitoring and authorized testing

| Command | Purpose / notes |
| --- | --- |
| `wifi-scan [--iface wlan0] [--csv FILE] [--pause]` | Lists nearby 2.4 GHz APs (BSSID, SSID, channel, signal, security). Usually scans directly while the STA uplink stays up. `--pause` runs `net-ctl wifi off` (driver reload), scans, and restores the saved mode on every exit path; expect a brief uplink drop (~10–30 s). Use `--pause` if a direct scan returns EBUSY. |
| `monitor-mode start\|stop\|status\|capture <out.pcap> [--seconds N] [--iface wlan0]` | Switches `wlan0` to passive monitor mode and restores the saved Wi-Fi mode afterwards. `capture` auto-starts/stops monitor mode, even on errors/Ctrl-C. No injection; uplink/AP is unavailable while active. |
| `ap-mode up [--ap+sta] <ssid> <password> [channel]`, `ap-mode off\|status\|log [lines]` | Starts/stops a WPA2 AP through `net-ctl.sh`. In `--ap+sta` the AP shares the STA channel (single radio). AP clients are bridged onto `br0`. |
| `evil-twin <clone-ssid> <clone-pass> <target-ssid> <target-pass> [channel] [--portal [port]]`, `evil-twin --restore\|--status` | Creates an authorized clone AP while uplinking to the target network via AP+STA. **Read the warning below before running.** |
| `captive-portal [--port N] [--background] [--pidfile FILE] [--log FILE] [--bind ADDR]` | Tiny fake login portal (GET `/`, POST `/login`, captive-probe redirects). Logs submitted fields to `logs/portal.log` (0600). Simulation use only. Backing files: `portal/captive_portal.py`, `portal/index.html`. |
| `wpa-audit [--seconds N] [--out FILE] [--iface wlan0] [--install]` | Passive WPA/WPA2 handshake/PMKID capture in monitor mode, converts to `.hc22000` if `hcxpcapngtool` is installed, and prints next steps. Captures only what is on the air; handshakes/PMKIDs may not appear during a short capture. `--install` installs `aircrack-ng` and `hcxtools`. |
| `rogue-ap-detect baseline [--csv FILE]\|check\|watch [seconds]\|show` | Baselines nearby BSSIDs and alerts on new BSSIDs, duplicate SSIDs across BSSIDs, channel changes, and security downgrades. Scans directly by default, falling back to `--pause` if the radio is busy. `watch` repeats every N seconds. Alerts append to `logs/rogue-alerts.log`. |

### USB gadget and remote access

| Command | Purpose / notes |
| --- | --- |
| `gadget list\|status\|switch <template> [name] [--force]\|restore\|persist <template> [name]` | Safe wrapper around the stock `gt` gadget manager (`/etc/gt/templates/*.scheme`). `switch` refuses to cut off a USB-network SSH session unless `--force`. `persist` edits `usb-gadget.service` and backs it up to `logs/usb-gadget.service.bak`. |
| `hid-type [--delay MS] [--file FILE \| --cmd CMD \| TEXT...] [--load] [--force] [--enter]` | Types text as a USB HID keyboard through `/dev/hidg0` (US layout, arrows/editing keys). `--load` switches the gadget to `hid`; `--force` is needed from USB SSH because the session drops. |
| `usb-mass build <sizeMB> [files...] [--image FILE] [--install-deps]`, `usb-mass attach [--image FILE] [--cdrom ISO] [--force]\|detach\|status` | Builds a FAT image with files under `::/files` and attaches it as a USB mass-storage/CD-ROM gadget. `build` needs `dosfstools` + `mtools`; `--install-deps` installs them. Attaching removes the NCM/ACM gadget, so use Wi-Fi SSH or serial. |
| `reverse-tunnel setup --vps HOST --user USER [--vps-port 22] [--remote-port 2222] [--key PATH] [--awg CONF]`, `start\|stop\|restart\|enable\|disable\|status\|logs [N]\|uninstall` | Persistent systemd reverse SSH tunnel from the stick to a VPS (`dbclient` by default; OpenSSH `ssh` if installed). Forwards VPS `127.0.0.1:<remote-port>` to stick `127.0.0.1:22`. Requires a private key on the stick whose public key is in the VPS user's `authorized_keys`, and `AllowTcpForwarding yes` on the VPS. Config is root-only `/etc/stick-tunnel.conf`. |

### Packet capture, lab isolation and pivot

| Command | Purpose / notes |
| --- | --- |
| `capture start [--iface IF] [--out FILE] [--filter "BPF"]`, `capture stop\|status\|summary [FILE]\|live [iface] [filter]` | Background `tcpdump` manager. Defaults to `br0` if up, else `wlan0`, and writes pcaps under `logs/captures/`. `summary` uses `tshark`; `live` runs foreground tcpdump. |
| `isolate-gateway on\|off\|status` | Inserts/deletes `FORWARD DROP` iptables rules for `br0`, cutting lab clients off from the real uplink while keeping DHCP/DNS and USB SSH. Rules do not survive a reboot or NetworkManager restart. |
| `fake-inet start [--iface br0] [--answer-ip 172.16.0.1] [--http-dir DIR] [--log FILE]`, `fake-inet stop\|status` | Fake Internet sinkhole (DNS + HTTP + redirects) for detonation labs. Pair with `isolate-gateway on`. Helper: `fake-inet.py`. |
| `responder-run [--iface IF] [--analyze] [--wpad] [--extra "args"]` | Responder wrapper (LLMNR/NBT-NS/mDNS poisoning and rogue auth) for authorized LAN tests. `--analyze` is passive. Requires Responder to be installed. |
| `pivot-hint` | Read-only hint sheet printing current addressing, routes, Wi-Fi subnet and copy-paste pivot commands to run **from your workstation** (ssh/sshuttle/proxychains belong there, not on the stick). |

### Toolkit install and blue-team helpers

| Command | Purpose / notes |
| --- | --- |
| `install-toolkit --list` / `install-toolkit [-y] [--dry-run] [--no-update] [--force] <group>...` | Staged `apt`/`pip` installer for optional groups: `wifi`, `net`, `web`, `ad`, `lab`, `blue`, `all`. Uses `--no-install-recommends`, checks free space, and skips unavailable packages. Run one heavy job at a time on this 469 MiB device. |
| `toolkit-status` | Read-only inventory: device/hostname, memory/disk, network interfaces and state files, running capture/honeypot/portal/fake-inet, installed/missing tool groups, DHCP/TCP listeners, etc. |
| `honeypot start [--standard] [--http-port N] [--ssh-port N] [--ftp-port N] [--telnet-port N]`, `honeypot stop\|status\|log [-f] [N]` | Lightweight multi-service honeypot (HTTP/SSH/FTP/Telnet) logging connection attempts. Defaults use high unprivileged ports 8080/2222/2121/2323; `--standard` uses 80/21/23 and self-sudoes. Helper: `honeypot.py`. |

Helper Python files (`fake-inet.py`, `honeypot.py`, `portal/captive_portal.py`,
`portal/index.html`) are invoked by their wrapper scripts; they are not meant
to be run directly.

## Typical workflows

### Authorized wireless assessment / rogue-AP monitoring

```sh
rogue-ap-detect baseline            # from a trusted location
rogue-ap-detect check               # quick comparison and alert report
rogue-ap-detect watch 120           # keep checking every 2 minutes
monitor-mode capture /home/user/tools/logs/survey.pcap --seconds 60
wpa-audit --seconds 120 --install
ap-mode up TestAP 'ChangeThisPass' 6
ap-mode off
```

### Isolated malware / lab exercise

```sh
isolate-gateway on                  # cut br0 clients off from real Internet
fake-inet start                     # DNS/HTTP sinkhole + redirects
honeypot start                      # optional fake services
capture start                       # capture lab traffic on br0
# ... exercise ...
capture stop
honeypot stop
fake-inet stop
isolate-gateway off
```

### Authorized evil-twin / captive-portal exercise

```sh
evil-twin CloneSSID 'ClonePass123' TargetSSID 'RealTargetPass' 6 --portal 80
# ... observe / collect only within the approved engagement ...
evil-twin --restore
```

**Critical:** `evil-twin.sh` saves the current `/etc/net-ctl.conf` to
`logs/net-ctl.conf.bak` and then **overwrites** `STA_SSID`/`STA_PASS` (target)
and `WIFI_SSID`/`WIFI_PASS`/`WIFI_CHANNEL` (clone AP), bringing up AP+STA with
a single driver reload. Passing the example placeholder `TargetPass` will
break the real uplink. Always finish with `evil-twin --restore`; if interrupted,
restore manually or run `net-ctl.sh set-sta <real-ssid> <real-pass>`.
The backup and state file contain sensitive credentials. `evil-twin` only
allows one active session at a time.

### USB gadget lab (keep Wi-Fi SSH or serial ready)

```sh
gadget list
gadget switch hid                   # from Wi-Fi SSH/serial: USB network drops
hid-type --cmd "id"
gadget restore                      # back to NCM + serial (ncm-acm)

usb-mass build 256 /home/user/payload.txt --install-deps
usb-mass attach
usb-mass detach

reverse-tunnel setup --vps vps.example.net --user tunnel
reverse-tunnel enable
reverse-tunnel status
```

Switching to `hid`/`mass`/RNDIS removes `usb0` and `ttyGS0`. If you are on USB
SSH (`172.16.0.1`), use Wi-Fi SSH (`user@<wlan0-ip>` if `wlan0` is up) or the
serial console, or accept `--force` and reconnect over Wi-Fi/serial.

### Optional tools

```sh
install-toolkit --list
sudo install-toolkit -y wifi net
toolkit-status
```

The lean image ships `iw`, `hostapd`, `dnsmasq`, `nmcli`, Dropbear
(`dbclient`) and `net-ctl.sh`, but **no Python 3, `tcpdump`, `tshark`, `pip`,
`mtools`, `dosfstools`, `aircrack-ng`, `hcxtools` or Responder**. Use
`kali-tools python3` (or `kali-tools tcpdump tshark`), `install-toolkit`, or the
individual script `--install` flags to fetch what is needed. Several scripts
(`gadget`, `hid-type`, `wifi-scan`, `fake-inet`, `honeypot`,
`captive-portal`, `rogue-ap-detect`) require Python 3.

## Logs, state and cleanup

Everything writable by these tools is under `/home/user/tools/logs/`:

- `captures/` and `capture-tcpdump.log` — packet captures.
- `rogue-baseline.tsv`, `rogue-alerts.log` — rogue-AP baseline and alerts.
- `portal.log`, `portal.pid`, `portal-stderr.log` — captive portal.
- `honeypot.log`, `honeypot.pid`, `honeypot-stderr.log` — honeypot.
- `fake-inet.log`, `fake-inet-stderr.log` — fake Internet sinkhole.
- `monitor-state`, `evil-twin.state`, `net-ctl.conf.bak`, `usb-gadget.service.bak`
  — temporary state/backups; remove sensitive files when the exercise ends.
- `wpa-*.pcap` / `.hc22000` — wireless capture output if you use defaults.

Before rebooting or handing off the stick, stop background services:

```sh
capture stop
honeypot stop
fake-inet stop
isolate-gateway off
evil-twin --restore        # only if evil-twin is active
monitor-mode stop          # only if monitor mode is active
```

Logs and pcaps can contain credentials or personal data. Treat them as
sensitive, copy them off if needed, then delete them.

## Safety, quirks and recovery

- **Authorization:** Use the offensive/impersonation features (`evil-twin`,
  `captive-portal`, `responder-run`, `wpa-audit`, `honeypot`, `hid-type`,
  `usb-mass`, `rogue-ap-detect`) only on networks, devices and people you own or
  have explicit written authorization to test. Intercepting traffic or cloning
  an SSID without authorization may be illegal.
- **wcn36xx radio is fragile/flaky:** It is a single 2.4 GHz radio with no
  injection. Driver reloads (`net-ctl.sh wifi off`, AP/monitor/evil-twin
  mode switches) can take 20–40 s and occasionally wedge the radio. Avoid
  needless `net-ctl.sh wifi off`. Direct `wifi-scan` normally works while
  associated; do not wrap long scans in external `timeout` (let them finish or
  press Ctrl-C so cleanup/restore runs). If a scan reports EBUSY, wait a few
  seconds and retry; avoid running two scans at once.
- **Wi-Fi recovery ladder:**
  1. `net-ctl.sh repair`
  2. `net-ctl.sh wifi sta` (retry after a few seconds)
  3. If the radio is wedged: `net-ctl.sh wifi off` then
     `net-ctl.sh wifi sta` (driver reload; can take a while). If AP or
     monitor mode was active, stop that script first.
  4. Last resort: `sudo /sbin/reboot -f` (`systemctl reboot` may be blocked by a
     NetworkManager inhibitor). After reboot, verify `/etc/net-ctl.conf` still
     has `WIFI_MODE='sta'` and the correct STA credentials.
- **USB LAN recovery:** After some reboots the USB bridge can come up without
  `br0`/`usb0` (`net: br0 has no 172.16.0.1/24 address` in the journal). From
  the workstation serial console `/dev/ttyACM0` (115200 baud, root autologin):

  ```sh
  sudo socat - /dev/ttyACM0,raw,echo=0,b115200
  # on the stick console:
  /usr/local/bin/net-ctl.sh usb lan
  ```

  Or `net-ctl.sh usb lan` over Wi-Fi SSH if reachable. USB gadget changes
  (`hid`, `mass`, RNDIS) also remove `usb0`/`ttyGS0`; restore with
  `gadget restore` or `usb-mass detach`.
- **`evil-twin` credentials:** See the critical warning in the workflow above.
  `--restore` restores the backup config, runs `net-ctl.sh repair`, applies the
  restored mode, and removes the state file. If `--restore` gets stuck, check
  for a running `net-ctl.sh`/`nmcli` and retry; verify `/etc/net-ctl.conf` has the
  real `STA_SSID` before rebooting.
- **`isolate-gateway` and `fake-inet`:** Rules are runtime-only and disappear on
  reboot or NetworkManager restart. Pair them for malware labs; stop both before
  returning to normal Internet access.
- **`monitor-mode` / `wpa-audit`:** Passive only; no frame injection. Uplink and
  AP are down while monitor mode is active; scripts restore the saved net-ctl
  mode afterwards. Cracking on the 4×A53 CPU is slow.
- **`reverse-tunnel`:** The VPS listener binds to `127.0.0.1` by default, not the
  public interface. Ensure key permissions (`600`), `AllowTcpForwarding yes`, and
  that the stick's public key is in the VPS user's `authorized_keys`. Test with
  `reverse-tunnel status` and `reverse-tunnel logs`.
- **RAM/disk:** 469 MiB RAM and ~2.9 GiB free eMMC. Run only one heavy install
  or capture at a time; `install-toolkit` checks free space and warns below
  200 MiB. pcap files grow quickly.
- **`sudo` hostname warning:** Messages like `unable to resolve host
  openstick-kali` are harmless; `toolkit-status` reports hostname/hosts mismatches.

## File layout

```text
/home/user/tools/                     this folder (copy of the toolkit)
/home/user/tools/README.md            this file
/home/user/tools/portal/              captive portal files
/home/user/tools/logs/                runtime state, logs, captures, backups
/usr/local/bin/<name> -> /home/user/tools/<name>.sh
/etc/net-ctl.conf                     root-only network configuration (0600)
/usr/local/bin/net-ctl.sh             Wi-Fi/USB/LTE controller
/etc/gt/templates/                    USB gadget templates
/etc/systemd/system/usb-gadget.service
/etc/systemd/system/stick-reverse-tunnel.service   (if configured)
/etc/stick-tunnel.conf                root-only reverse-tunnel config (if configured)
```

Root-owned scripts re-exec through `sudo` as needed and resolve their real path
through symlinks, so invoking them from `/usr/local/bin` works normally.

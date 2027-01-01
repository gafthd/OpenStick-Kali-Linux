# Kali Linux for Openstick (JZ02_V30 - MSM8916)

Community Kali GNU/Linux Rolling image for the **JZ02_V30** MSM8916 4G USB
stick (`xiaoxun,jz02-v30`). This repository provides the flashing/install guides
and prebuilt fastboot images as GitHub Releases.

> [!WARNING]
> This firmware is only for **JZ02_V30** hardware. It is not an official Kali
> Linux or OpenStick release. Flashing replaces the operating system on the
> stick; a wrong board image or an interrupted flash can brick the device.
> Keep a full EDL backup before flashing.

## Quick links

- [Releases](https://github.com/gafthd/OpenStick-Kali-Linux/releases) — prebuilt fastboot images, checksums and release notes
- [Install guide (prebuilt images)](INSTALL.md) — step-by-step install from GitHub release assets
- [Flashing guide](FLASHING.md) — detailed backup, EDL/fastboot recovery and network reference
- [Release notes](docs/RELEASE_NOTES.md) — versions, artifact hashes and known issues
- [Build notes](docs/BUILD_NOTES.md) — lean rootfs changes, measurements and on-demand tools
- [Helper script toolkit](stick102-tools/README.md) — optional Wi-Fi/USB/lab helper scripts for the stick

## What is included

| | |
| --- | --- |
| Board | JZ02_V30 (bootloader/lk2nd profile `xiaoxun,jz02-v30`), DTB `msm8916-xiaoxun-jz02-v30-minimal.dtb` (renamed original minimal DTB) |
| OS | Kali GNU/Linux Rolling (native rootfs, no chroot) |
| Kernel | `7.3.10-msm8916` (pinned linux-MSM8916 kernel release) |
| Hostname | `openstick` (generated per-device identity on first boot) |
| USB network | CDC-NCM `usb0` in LAN bridge `br0`, stick at **`172.16.0.1/24`** |
| Default login | `user` / password `1` (passwordless sudo); root login disabled |
| Wi-Fi | wcn36xx; **off by default**; managed by `net-ctl.sh` |
| Modem/LTE | **not included**: no ModemManager, no `ssreqd`, LTE off |
| Web UI | not built (`NET_WEB=0`) |
| Tools | None preinstalled — install on demand with `kali-tools <group>`; Kali zsh shell (`zsh-syntax-highlighting`, `zsh-autosuggestions`), `kali-defaults`, `fastfetch`, `gt` |
| Rootfs | 3 GiB sparse image (~250 MiB sparse file), 3.4 GiB ext4 partition, ~2.9 GiB (3.1 GB) free after first-boot resize |
| Toolkit | Optional helper scripts in [`stick102-tools/`](stick102-tools/README.md); not preinstalled in the image |
| RAM | ~469 MiB visible; zram swap enabled |
| Logs | systemd journal in RAM (volatile, to limit eMMC wear) |

The image contains **no personal data**: no preconfigured Wi-Fi credentials, no
SSH host keys and no `/etc/machine-id`. Each device generates its own machine ID
and SSH host keys on first boot. The release also contains no calibration
partitions and no full-eMMC image.

## First boot

1. Connect the stick to a Linux host by USB. Wait for the CDC-NCM interface to
   get a DHCP lease.
2. Log in over USB:

   ```sh
   ssh user@172.16.0.1
   # password: 1
   ```

   The first login shows a warning to change the password. Do it before
   connecting the stick to an untrusted network:

   ```sh
   passwd
   ```

   Root SSH login is disabled. Use `sudo` for administrative commands.

3. Wi-Fi is off by default. Configure and enable it with `net-ctl.sh`:

   ```sh
   # Join an existing network
   net-ctl.sh set-sta "YourSSID" "YourPassword"
   net-ctl.sh wifi sta

   # Or create a hotspot (password at least 8 characters)
   net-ctl.sh set-ap "OpenStick" "ChangeThisPassword"
   net-ctl.sh wifi ap
   ```

   Other modes: `wifi ap+sta`, `wifi off`. Check state with
   `net-ctl.sh status`. The script re-executes itself through `sudo`; if you
   call it as root use `sudo /usr/local/bin/net-ctl.sh`.

4. Optional: change the hostname and keep it resolvable in `/etc/hosts`
   (otherwise `sudo` warns `unable to resolve host <name>`):

   ```sh
   sudo hostnamectl set-hostname my-stick
   echo '127.0.1.1 my-stick' | sudo tee -a /etc/hosts
   ```

If you reflash the same stick, its SSH host key changes; remove the old entry
on your workstation with `ssh-keygen -R 172.16.0.1`.

## Installing tools (optional)

The image ships a lean Kali rootfs with no penetration-testing tools, so most
of the eMMC stays free for your own data and packages. Bring up Wi-Fi or USB
WAN first (`net-ctl.sh`), then install tool groups on demand:

```sh
kali-tools basics     # nmap tcpdump sqlmap hydra ffuf gobuster dirb
kali-tools recon      # nikto whatweb enum4linux-ng smbclient snmp onesixtyone ike-scan
kali-tools pcap       # tshark
kali-tools exploits   # exploitdb
kali-tools all        # all of the above
kali-tools <package>  # any Kali package, e.g. kali-tools wpscan
```

`kali-tools` runs `apt-get update` and installs with
`--no-install-recommends`, then cleans the apt cache. Packages are not
pre-cached, so the stick needs network access while installing.

## Helper script toolkit (optional)

[`stick102-tools/`](stick102-tools/README.md) contains optional helper scripts
for the stick: Wi-Fi survey/monitor mode, AP/captive-portal/evil-twin lab
exercises, USB gadget switching (HID, mass storage, reverse tunnel), packet
capture, fake-Internet isolation and blue-team status/honeypot helpers. They
are not installed in the image; copy them to `/home/user/tools/` and run
[`stick102-tools/install-toolkit.sh`](stick102-tools/install-toolkit.sh) if you
want them. Use offensive/impersonation features only on devices and networks
you own or are explicitly authorized to test.

## What users should know

- **Hardware:** only JZ02_V30 (`xiaoxun,jz02-v30`). Check the board silkscreen;
  do not flash a JZ0145 v33 or other MSM8916 stick with this release.
- **4G/LTE is disabled:** the modem stack was deliberately removed to save
  eMMC and RAM. There is no ModemManager or `ssreqd`; `LTE_MODE` is off and LTE
  commands exist only for compatibility. Use USB or Wi-Fi networking.
- **No web interface:** configure networking with `net-ctl.sh` over SSH.
- **No AmneziaWG:** the AmneziaWG tools and kernel module are not included.
- **Wi-Fi prerequisites are already handled:** the wcn36xx firmware loader,
  power-save/MAC/PMF NetworkManager defaults, hostapd handling in `net-ctl.sh`,
  and the Wi-Fi watchdog are part of the image. The first `wifi sta` after the
  default `off` mode reloads the driver cleanly, avoiding stuck-scan errors.
- **No extra modules or libraries are needed on the stick:** kernel modules,
  Wi-Fi firmware and USB gadget support are already installed. No Kali tools
  are preinstalled: use `kali-tools <group>` (or plain `apt`) to add them;
  see [Installing tools](#installing-tools-optional). The optional helper
  toolkit requires Python 3 and extra tools; install them with `kali-tools`
  or `install-toolkit.sh` before using scripts that need them.
- **Calibration matters:** the release intentionally does not include
  `persist`, `modem`, `modemst*`, `fsc`, `fsg` or `sec`. Back up your own
  partitions before flashing and restore them afterwards. Never use another
  device's calibration files.
- **First boot takes longer:** the root filesystem auto-resizes to fill its
  partition and generates a new machine ID and SSH host keys.
- **Flashing `rootfs` takes minutes:** the sparse image expands to 3 GiB on
  the device (about 16 minutes in the tested lean flash; the write is limited
  by eMMC speed, not the sparse file size). Do not put a short timeout on
  `fastboot flash rootfs`.
- **Power/heat/eMMC:** journald is volatile and background apt timers are
  disabled to reduce eMMC writes. The device has limited RAM; heavy tools may
  use zram swap.
- **SSH:** root/passwordless root login is disabled. The default `user` password
  is public and must be changed by the user.

## Files in a release

Prebuilt images are published on the
[Releases page](https://github.com/gafthd/OpenStick-Kali-Linux/releases). Each
release carries:

`aboot.mbn`, `hyp.mbn`, `rpm.mbn`, `sbl1.mbn`, `tz.mbn`, `gpt_both0.bin`,
`boot.bin`, `rootfs.bin`, `SHA256SUMS`.

The release does **not** include `full_emmc.bin` or calibration backups. See
[INSTALL.md](INSTALL.md) for the quick install steps and
[FLASHING.md](FLASHING.md) for the full backup/recovery reference.

## Repository layout

| Path | Purpose |
| --- | --- |
| `INSTALL.md` | Quick install guide using the prebuilt GitHub release images |
| `FLASHING.md` | Full backup, flashing, recovery and networking reference |
| `docs/RELEASE_NOTES.md` | Release highlights, hashes and test notes |
| `docs/BUILD_NOTES.md` | Lean rootfs build notes and measurements |
| `stick102-tools/` | Optional on-device helper script toolkit |

## License and third-party software

The documentation is provided with the MIT-licensed OpenStick builder project
(see `LICENSE`). The image contains GPL/LGPL and other third-party components —
see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). No warranty is provided.

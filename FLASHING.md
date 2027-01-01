# Flashing Kali Linux on a JZ02_V30

For a concise start-to-finish walkthrough using the prebuilt GitHub release
images, see [INSTALL.md](INSTALL.md). This page is the full reference with
backup, EDL/fastboot recovery and post-install details.

> [!WARNING]
> **Read this whole page first.** This firmware targets only **JZ02_V30**
> (`xiaoxun,jz02-v30`). Flashing the wrong board, writing `gpt_both0.bin` as a
> raw image, or interrupting the rootfs write can brick the stick. Keep your
> own full EDL backup until the device boots and passes the checks below.

## 1. Before you start

You need:

- the JZ02_V30 stick and a data-capable USB cable
- a **Linux host** (bare metal recommended; USB passthrough in VMs is
  unreliable)
- `fastboot` (`android-tools` / `fastboot` package)
- Python 3 + venv + git for the EDL client
- `sha256sum`
- optional: `screen` or `picocom` for the USB serial console
- about 10 GB of free disk space for backups and the release files

Install EDL (the upstream client is `bkerler/edl`; PyPI builds are often stale):

```sh
python3 -m venv ~/.local/edl-venv
git clone --depth 1 https://github.com/bkerler/edl /tmp/edl-src
~/.local/edl-venv/bin/pip install /tmp/edl-src
EDL=~/.local/edl-venv/bin/edl
```

You also need an MSM8916 Firehose loader (`prog_emmc_firehose_8916.mbn`). Get
it from the OpenStick installer project or your device's original flashing
package; check its license. The build/test image used the loader with SHA-256
`959439aa5864685999b713c3ed12ad5fa408149648b670a9a9ef77bcc9dcab14`; verify any
copy you download.

> Host flashing does **not** need the build dependencies (cross-compiler, qemu,
> debootstrap, etc.). The stick also needs **no extra modules or libraries**:
> kernel, firmware, USB gadget support and wcn36xx are already in the images.
> Kali tools are not preinstalled; add them after first boot with
> `kali-tools <group>` (see README.md).

## 2. Download and verify the release

Download from the GitHub **Releases** page, not from the git checkout:

`aboot.mbn`, `hyp.mbn`, `rpm.mbn`, `sbl1.mbn`, `tz.mbn`, `gpt_both0.bin`,
`boot.bin`, `rootfs.bin`, `SHA256SUMS`.

```sh
sha256sum -c SHA256SUMS
```

Do not continue if a checksum fails. The release does not contain any
calibration partitions or full-eMMC image — those are unique to your stick.

## 3. Back up your stick (mandatory)

Put the stick into EDL mode: unplug it, hold its button while plugging it in.
`lsusb` should show:

```text
05c6:9008 Qualcomm, Inc. Gobi Wireless Modem (QDL mode)
```

Check the loader/partition table:

```sh
LOADER=/path/to/prog_emmc_firehose_8916.mbn
sudo "$EDL" --loader="$LOADER" printgpt
```

Create a **private** backup directory and dump the calibration partitions and
the full eMMC:

```sh
BK=~/jz02-backup-$(date +%Y%m%d)
mkdir -p "$BK"

for n in fsc fsg modem modemst1 modemst2 persist sec; do
    sudo "$EDL" --loader="$LOADER" r "$n" "$BK/${n}.bin" > "$BK/${n}.log" 2>&1
done

sudo "$EDL" --loader="$LOADER" rf "$BK/full_emmc.bin" > "$BK/full_emmc.log" 2>&1
(cd "$BK" && sha256sum *.bin > calibration.sha256)
```

Expected sizes on this stick family: `persist` 32 MB, `modem` 64 MB, the small
calibration partitions a few KB/MB, and `full_emmc.bin` about 3.7 GB. Some
small partitions can be all-zero on a particular unit; restore them as backed
up anyway.

> Keep this directory private: it contains your device's unique calibration
> and identifiers. **Never share it and never flash another stick's backup.**
> It is also your recovery path if flashing fails.

If EDL hangs at `Mode detected: sahara` after an earlier failed attempt,
unplug the stick and reconnect it in EDL mode again.

## 4. Enter fastboot

The reliable path is to write the new `aboot.mbn` from EDL and reset:

```sh
sudo "$EDL" --loader="$LOADER" w aboot aboot.mbn
sudo "$EDL" --loader="$LOADER" reset
```

Wait a few seconds and check:

```sh
sudo fastboot devices
```

If the stick instead boots an existing Linux system on the device and never
enters fastboot, rename its extlinux config and reboot it:

```sh
ssh user@172.16.0.1 \
  'sudo mv /boot/extlinux/extlinux.conf /boot/extlinux/extlinux.conf.bak && sudo sync && sudo reboot'
```

Then `fastboot devices` should list it (`18d1:d00d` in `lsusb`).

If it is stuck or no fastboot appears, force a clean fastboot session from EDL
by zeroing `boot` and resetting (this was needed when a previous fastboot
transfer was interrupted):

```sh
truncate -s 67108864 /tmp/zeros64m.bin
sudo "$EDL" --loader="$LOADER" w boot /tmp/zeros64m.bin
sudo "$EDL" --loader="$LOADER" reset
```

Do not use `edl e boot` with this loader: it can fail with
`No storage drive number`.

## 5. Flash the firmware

Run from the directory containing the release files:

```sh
sudo fastboot flash partition gpt_both0.bin
sudo fastboot flash aboot aboot.mbn
sudo fastboot flash hyp hyp.mbn
sudo fastboot flash rpm rpm.mbn
sudo fastboot flash sbl1 sbl1.mbn
sudo fastboot flash tz tz.mbn
sudo fastboot flash boot boot.bin
sudo fastboot flash rootfs rootfs.bin
```

Notes:

- **`gpt_both0.bin` is a partition-table template**, not a disk image. Only
  `fastboot flash partition gpt_both0.bin` may write it (lk2nd patches it to
  the real eMMC size). Writing it raw leaves an unusable partition table.
- **Do not interrupt `rootfs`.** The sparse image expands to about 3 GiB on
  the device and took about 16 minutes in the tested lean flash; `fastboot`
  shows no progress while lk2nd writes to eMMC. Every chunk must report
  `OKAY`. Do not wrap it in a short `timeout`.
- If the USB/fastboot protocol gets stuck after killing a transfer, recover
  with the EDL zero-`boot` procedure above, then re-flash `boot` and `rootfs`.

## 6. Restore your own calibration and reboot

Using **your own** backup from step 3:

```sh
for n in fsc fsg modem modemst1 modemst2 persist sec; do
    sudo fastboot flash "$n" "$BK/${n}.bin"
done
sudo fastboot reboot
```

The stick boots into Kali. If you want to restore your original firmware later,
use your own `full_emmc.bin` via EDL (`edl wf full_emmc.bin`); never use someone
else's image.

## 7. First boot and connection

Wait for the USB gadget (`1d6b:0104 Multifunction Composite Gadget` in
`lsusb`). The host's new CDC-NCM interface gets a DHCP lease; the stick is
**`172.16.0.1`**.

```sh
ssh user@172.16.0.1
# password: 1
```

- Root SSH login is disabled. Use `sudo`.
- The default login shell is Kali's zsh (with syntax highlighting and
  autosuggestions); `fastfetch` is installed.
- The image generates a new machine ID and new SSH host keys on first boot. If
  this host previously connected to the stick, clear the old key:
  `ssh-keygen -R 172.16.0.1`.
- The USB serial console is available at 115200 baud (`ttyACM0` on the host,
  `/dev/ttyGS0` on the stick) with a normal login prompt; root auto-login is
  disabled.
- Change the default password immediately:
  ```sh
  passwd
  ```
- Set a personal hostname if desired:
  ```sh
  sudo hostnamectl set-hostname my-jz02
  ```

### Configure Wi-Fi

Wi-Fi is **off** by default and no network credentials are baked into the
image.

```sh
# Join an existing network
net-ctl.sh set-sta "YourSSID" "YourPassword"
net-ctl.sh wifi sta

# Or use the stick as an access point (password >= 8 chars)
net-ctl.sh set-ap "OpenStick" "ChangeThisPassword"
net-ctl.sh wifi ap

# Combined / disable
net-ctl.sh wifi ap+sta
net-ctl.sh wifi off
net-ctl.sh status
```

`net-ctl.sh` re-executes itself through `sudo`; run it without `sudo`, or use
`sudo /usr/local/bin/net-ctl.sh`.

Wi-Fi settings are stored in `/etc/net-ctl.conf` and survive reboots. If you
enable the AP, change the factory placeholder AP password first.

## 8. What to know after flashing

- **No 4G/LTE:** ModemManager and `ssreqd` are intentionally absent and LTE is
  off. Only USB and Wi-Fi networking are supported.
- **No web UI:** manage the device via SSH and `net-ctl.sh`.
- **Kali:** the lean image ships no tools, so most of the root filesystem is
  free. `apt` works; install tools on demand with `kali-tools <group>` or
  `kali-tools <package>` (needs Wi-Fi or USB WAN for network access).
- **Storage wear:** journald is volatile (logs vanish on reboot) and apt
  background timers are disabled to reduce eMMC writes.
- **`msm-firmware-loader`** is a oneshot service that shows `inactive` after
  success; check `systemctl show -p Result msm-firmware-loader` for
  `Result=success`.
- **Wi-Fi quirks:** wcn36xx power-save/MAC/PMF settings are applied through
  NetworkManager conf.d; the AP is owned by `net-ctl.sh`/hostapd, not the
  disabled `hostapd.service` unit.

## 9. Troubleshooting

| Symptom | Fix |
| --- | --- |
| EDL never appears | Unplug, hold the stick button while plugging; check `lsusb` for `05c6:9008` |
| EDL stalls at `Mode detected: sahara` | Unplug/replug in EDL mode and retry |
| `fastboot devices` is empty | Try the EDL zero-`boot` recovery in step 4; check cable/port |
| `fastboot flash rootfs` hangs | Do not kill and retry blindly: recover to a fresh fastboot via EDL zero-`boot`, then flash `boot` + `rootfs` |
| SSH says host identification changed | `ssh-keygen -R 172.16.0.1` (new image = new host keys) |
| SSH login fails | Use `user` / `1` over USB; root login is disabled; check the serial console |
| No Wi-Fi after configuring | `net-ctl.sh status`; check `iw dev wlan0 link`; try `sudo systemctl restart net-ctl` |
| No internet | `ip route`; check default route via `wlan0`; `ping 1.1.1.1` |
| Need original firmware | Restore your own EDL full backup; never download another stick's backup |

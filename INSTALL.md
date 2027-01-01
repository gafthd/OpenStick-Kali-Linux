# Install Kali on a JZ02_V30 from a prebuilt release

This is the quick step-by-step guide for installing Kali GNU/Linux Rolling on a
**JZ02_V30** stick using the prebuilt fastboot images from GitHub Releases.
No build tools are required on the host.

> [!WARNING]
> **JZ02_V30 only** (`xiaoxun,jz02-v30`). This image is not for other
> MSM8916 sticks or an official Kali/OpenStick release. Flashing replaces the
> operating system on the stick; keep a full EDL backup before flashing.

For extra detail, recovery procedures and serial-console notes, see the full
[FLASHING.md](FLASHING.md) guide.

## What you need

- A JZ02_V30 stick and a data-capable USB cable
- A Linux host (bare metal recommended) with `fastboot` (`android-tools`)
- Python 3 + venv + git for the EDL client (`bkerler/edl`)
- An MSM8916 Firehose loader (`prog_emmc_firehose_8916.mbn`) from the
  OpenStick installer project or your device's original flashing package; the
  tested loader has SHA-256
  `959439aa5864685999b713c3ed12ad5fa408149648b670a9a9ef77bcc9dcab14`
- About 10 GB free disk space for backups and release files

Install the EDL client if you do not have it yet:

```sh
python3 -m venv ~/.local/edl-venv
git clone --depth 1 https://github.com/bkerler/edl /tmp/edl-src
~/.local/edl-venv/bin/pip install /tmp/edl-src
EDL=~/.local/edl-venv/bin/edl
LOADER=/path/to/prog_emmc_firehose_8916.mbn
sha256sum "$LOADER"   # expect 959439aa5864685999b713c3ed12ad5fa408149648b670a9a9ef77bcc9dcab14
```

## 1. Download the prebuilt images

Open the [latest release](https://github.com/gafthd/OpenStick-Kali-Linux/releases/latest)
and download **all** of these files into one directory (for example
`~/jz02-v30/`):

`aboot.mbn`, `hyp.mbn`, `rpm.mbn`, `sbl1.mbn`, `tz.mbn`, `gpt_both0.bin`,
`boot.bin`, `rootfs.bin`, `SHA256SUMS`.

Verify them before touching the stick:

```sh
cd ~/jz02-v30
sha256sum -c SHA256SUMS
```

Every file should print `OK`. Do not continue if any checksum fails.

## 2. Back up your stick (mandatory)

Put the stick into **EDL mode**: unplug it, then hold its button while plugging
it into the Linux host. `lsusb` should show:

```text
05c6:9008 Qualcomm, Inc. Gobi Wireless Modem (QDL mode)
```

Check the partition table and dump a private backup:

```sh
BK=~/jz02-backup-$(date +%Y%m%d)
mkdir -p "$BK"

sudo "$EDL" --loader="$LOADER" printgpt

for n in fsc fsg modem modemst1 modemst2 persist sec; do
    sudo "$EDL" --loader="$LOADER" r "$n" "$BK/${n}.bin" > "$BK/${n}.log" 2>&1
done

sudo "$EDL" --loader="$LOADER" rf "$BK/full_emmc.bin" > "$BK/full_emmc.log" 2>&1
(cd "$BK" && sha256sum *.bin > calibration.sha256)
```

Expected sizes on this stick family: `persist` 32 MB, `modem` 64 MB, the small
calibration partitions a few KB/MB, and `full_emmc.bin` about 3.7 GB.

> Keep this backup private: it contains your device's unique calibration and
> identifiers. Never share it, never flash another stick's backup, and never
> commit it to the repository. It is also your recovery path if flashing fails.

## 3. Enter fastboot

From the release directory, write the new bootloader over EDL and reset:

```sh
sudo "$EDL" --loader="$LOADER" w aboot ~/jz02-v30/aboot.mbn
sudo "$EDL" --loader="$LOADER" reset
```

Wait a few seconds, then check:

```sh
sudo fastboot devices
```

If the stick boots an existing Linux system instead of fastboot, rename its
extlinux config and reboot it, then retry:

```sh
ssh user@172.16.0.1 \
  'sudo mv /boot/extlinux/extlinux.conf /boot/extlinux/extlinux.conf.bak && sudo sync && sudo reboot'
```

If it is still stuck, force a clean fastboot session from EDL by zeroing the
boot partition and resetting:

```sh
truncate -s 67108864 /tmp/zeros64m.bin
sudo "$EDL" --loader="$LOADER" w boot /tmp/zeros64m.bin
sudo "$EDL" --loader="$LOADER" reset
```

## 4. Flash the images

Run from the directory containing the downloaded release files:

```sh
cd ~/jz02-v30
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

- `gpt_both0.bin` is a **partition-table template**, not a disk image. Only
  `fastboot flash partition gpt_both0.bin` writes it correctly.
- **Do not interrupt `rootfs`.** The sparse image expands to about 3 GiB and
  takes roughly 10–16 minutes to write; `fastboot` shows no progress while
  lk2nd writes to eMMC. Every chunk must report `OKAY`. Do not wrap it in a
  short `timeout`.

## 5. Restore your calibration and reboot

Using **your own** backup from step 2:

```sh
for n in fsc fsg modem modemst1 modemst2 persist sec; do
    sudo fastboot flash "$n" "$BK/${n}.bin"
done
sudo fastboot reboot
```

The release itself contains no calibration partitions or full-eMMC image.

## 6. First boot and SSH

Wait for the USB gadget to appear and the host's CDC-NCM interface to obtain a
DHCP lease. The stick is at **`172.16.0.1`**:

```sh
ssh-keygen -R 172.16.0.1 2>/dev/null || true
ssh user@172.16.0.1       # password: 1
```

Change the default password immediately, before connecting the stick to an
untrusted network:

```sh
passwd
```

Root SSH login is disabled; use `sudo` for administrative commands. The stick
generates its own machine ID and SSH host keys on first boot.

## 7. Configure networking (Wi-Fi or USB WAN)

Wi-Fi is **off by default** and no credentials are baked into the image. Join
an existing network or create a hotspot:

```sh
# Join an existing Wi-Fi network
net-ctl.sh set-sta "YourSSID" "YourPassword"
net-ctl.sh wifi sta

# Or create a hotspot (password at least 8 characters)
net-ctl.sh set-ap "OpenStick" "ChangeThisPassword"
net-ctl.sh wifi ap

# Other modes / status
net-ctl.sh wifi ap+sta
net-ctl.sh wifi off
net-ctl.sh status
```

`net-ctl.sh` re-executes itself through `sudo`; run it without `sudo` (or use
the full path `sudo /usr/local/bin/net-ctl.sh`). Wi-Fi settings persist across
reboots in `/etc/net-ctl.conf`. USB networking at `172.16.0.1` works without
Wi-Fi.

## 8. Install tools on demand

The image is a lean Kali rootfs with **no penetration-testing tools
preinstalled**, leaving about 2.9 GiB free on `/dev/root` for packages and your
own files. With Wi-Fi or USB WAN available:

```sh
kali-tools basics      # nmap tcpdump sqlmap hydra ffuf gobuster dirb
kali-tools recon       # nikto whatweb enum4linux-ng smbclient snmp onesixtyone ike-scan
kali-tools pcap        # tshark
kali-tools exploits    # exploitdb
kali-tools all         # all of the above
kali-tools <package>   # any Kali apt package, e.g. kali-tools wpscan
```

`kali-tools` runs `apt-get update`, installs with `--no-install-recommends`
and cleans the apt cache/lists. Plain `apt` also works. `kali-linux-headless`
(~5.4 GiB) does not fit the 3.4 GiB partition.

## Troubleshooting

- **Fastboot never appears:** try the EDL zero-`boot` procedure above, or
  re-enter EDL mode (unplug and replug while holding the button).
- **`Writing 'rootfs'` takes a long time:** normal — the 3 GiB sparse image is
  expanded on-device. Wait for `OKAY` (about 16 minutes in the tested flash).
- **Fastboot hangs mid-write:** recover with EDL zero-`boot`, then re-flash
  `boot.bin` and `rootfs.bin`.
- **No USB network / DHCP:** check `lsusb` for the composite gadget, reconnect
  the stick, and see [FLASHING.md](FLASHING.md).
- **Wrong device clock:** the stick has no RTC; the date updates after NTP
  syncs over a working network.
- **Reflashing changed the SSH host key:** run `ssh-keygen -R 172.16.0.1`.

For full details on backups, EDL, serial console, recovery and networking, see
[FLASHING.md](FLASHING.md).

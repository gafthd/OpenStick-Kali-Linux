# Kali Rolling for JZ02_V30 — 2027-01-02

Community Kali GNU/Linux Rolling image for the **JZ02_V30** MSM8916 4G USB
stick (`xiaoxun,jz02-v30`).

## Highlights

- **Board:** JZ02_V30 only. DTB `msm8916-xiaoxun-jz02-v30-minimal.dtb`
  (`model = "JZ02_V30 4G Modem Stick"`,
  `compatible = "xiaoxun,jz02-v30", "qcom,msm8916"`) and lk2nd profile
  `xiaoxun,jz02-v30` built into `aboot.mbn`.
- **Kernel:** `7.3.10-msm8916` (pinned linux-MSM8916 release).
- **OS:** native Kali GNU/Linux Rolling arm64 rootfs; Kali zsh shell
  (`zsh-syntax-highlighting`, `zsh-autosuggestions`, Kali prompt) and
  `fastfetch`.
- **Tools:** none preinstalled (lean appliance rootfs, 210 packages, ~320 MiB
  installed). Install tool groups on demand after first boot with
  `/usr/local/bin/kali-tools` (`basics`, `recon`, `pcap`, `exploits`, `all`)
  or plain `apt`; see [BUILD_NOTES.md](BUILD_NOTES.md).
- **Network:** USB CDC-NCM LAN (`172.16.0.1/24`), Wi-Fi managed by
  `net-ctl.sh` (off by default, no credentials baked in); no modem/LTE stack
  and no web UI.
- **Wi-Fi fix:** switching from the default `off` mode to `sta` now reloads
  `wcn36xx` with the radio unblocked and always resets the driver when coming
  from another mode. This fixes the stuck-scan (`SCAN-FAILED ret=-16`) race
  that previously made `wifi sta` fail with `ssid-not-found` until the module
  was reloaded manually.
- **Accounts:** default login `user` / `1` with passwordless `sudo`; root
  login disabled. Change the default password after first boot.
- **Privacy:** no `/etc/machine-id`, SSH/Dropbear host keys, NetworkManager
  Wi-Fi profile, shell histories, build logs or personal strings in the image.
  Machine ID and Dropbear host keys are generated on first boot.
- **AmneziaWG:** not included (no packages, binaries or `amneziawg.ko`).
- **Optional helper toolkit:** `stick102-tools/` in the repository provides
  helper scripts for Wi-Fi survey/monitor mode, lab AP/captive-portal/evil-twin
  exercises, USB gadget switching, packet capture and blue-team checks. They
  are **not** baked into the image; copy them to `/home/user/tools/` and run
  `install-toolkit.sh` if wanted.
- **Rootfs:** 3 GiB sparse image (262,001,140-byte `rootfs.bin`, 3.4 GiB
  partition), content 309,343,625 bytes (~295 MiB) against the 419,430,400-byte
  (~400 MiB) gate. After the first-boot resize, **3,148,513,280 bytes
  (~2.93 GiB / 3.15 GB)** are free on the 3.33 GiB ext4 filesystem. Most of the
  eMMC is available for user data and on-demand packages.

## Release assets

The release provides these fastboot assets as downloads (they are not committed
to the git tree). The release intentionally does **not** include calibration
partitions or a full-eMMC image.

```text
b1bc9c811892d4c747fafbb9ddd92898689625022c335d2eb7e87566493f7044  aboot.mbn
c6414843b635a2b3e7ec58bc5a6c6c7c7aef7f5a31898dc5923c2085c9de1a2d  hyp.mbn
9b1c3b84678dece48c7ace304e81a2277aa51b1ca5d7fd753953c2e135b02319  rpm.mbn
c4a0d1bae403d8ba976b3c5282d2b14d7718363ab19c0dd8154b16d0727a8677  sbl1.mbn
2daaedaafeee5697b6d85aa329cc6af9bc7e661677e4594d75efb54e4b53fea1  tz.mbn
ffc7bd063be34a3e06f78d0c80eb86b38c5c00a80a86cbb628e0ca9064d7d28c  gpt_both0.bin
4656b6e05235ff6153a5612e33a5c8195db8d381ba43a40d39053b7ff7ebd344  boot.bin
9a3d66a0810bfd82d8ba46faddc348d8cf5f1d7092498af2de7aa6f44eef8cb0  rootfs.bin
```

The same checksums are attached as `SHA256SUMS`. Verify with
`sha256sum -c SHA256SUMS` before flashing. See
[INSTALL.md](https://github.com/gafthd/OpenStick-Kali-Linux/blob/main/INSTALL.md)
for the step-by-step install guide using these prebuilt images, and
[FLASHING.md](https://github.com/gafthd/OpenStick-Kali-Linux/blob/main/FLASHING.md)
for detailed backup, EDL/fastboot recovery and post-install notes.

## Tested

- Lean build completed from the source tree on a privileged Debian 13 LXC
  (`NET_WEB=0`, `MODEM_TOOLS=0`, `build.sh` exit 0): rootfs content size
  309,343,625 bytes against the 419,430,400-byte gate; `rootfs.tgz` is
  98,658,887 bytes and sparse `rootfs.bin` is 262,001,140 bytes (2,369 sparse
  chunks, 3 GiB expanded).
- Build-time artifact checks on this lean image: DTB `model`/`compatible`,
  `aboot.mbn` JZ02_V30 strings, `boot.bin` extlinux pointing at
  `msm8916-xiaoxun-jz02-v30-minimal.dtb` with kernel `7.3.10-msm8916`, no
  preinstalled Kali tools/python3/ModemManager/`ssreqd`/AmneziaWG, no
  machine-id, host keys, random-seed, shell history or Wi-Fi profile;
  `/usr/local/bin/kali-tools --help` works and `SHA256SUMS` verifies all 8
  assets.
- First-boot-sized ext4 filesystem in `out/openstick-full_emmc.bin` reports
  3,148,513,280 bytes free (2.93 GiB) of 3.33 GiB (measured with `dumpe2fs`).
- Flashed the lean image over EDL/fastboot to a JZ02_V30 and boot-tested:
  - `/proc/device-tree/model` reports `JZ02_V30 4G Modem Stick`, compatible
    `xiaoxun,jz02-v30`, booted with
    `msm8916-xiaoxun-jz02-v30-minimal.dtb` and kernel `7.3.10-msm8916`.
  - SSH `user`/`1` works on `172.16.0.1`, `sudo` works; `fastfetch` and Kali
    zsh (with autosuggestions/syntax highlighting) work for `user` and `root`.
  - No preinstalled tools (`nmap`, `sqlmap`, `exploitdb`, `tshark`),
    `python3`, `ModemManager`, `ssreqd` or AmneziaWG packages/modules/binaries
    are present; `/usr/local/bin/kali-tools --help` works.
  - First-boot machine ID and Dropbear host keys are generated on-device
    (absent from the release `rootfs.bin`).
  - Wi-Fi defaults to off with empty STA credentials; only system
    NetworkManager profiles exist. `msm-firmware-loader` reports
    `Result=success`; no failed systemd units.
  - `/dev/root` reports 3,097,391,104 bytes (~2.9 GiB) available of 3.59 GB
    (3.4 GiB partition) after first-boot resize.
  - Calibration partitions restored from the device's own EDL backup after
    flashing; the release contains no calibration data.
- Wi-Fi mode transition regression test (`off` → `sta` reloading `wcn36xx`
  and connecting in ~11 seconds) was performed on the earlier full-toolset
  2027-01-01 build with the same board/kernel/network configuration; it was
  not re-run on the lean image (default `off` state was verified).

## Known notes

- No Kali tools are preinstalled. `kali-tools <group>` (or `apt`) needs
  Wi-Fi or USB WAN connectivity while installing. Large groups still consume
  eMMC: for example `exploitdb` is ~193 MiB and the `tshark`/`libwireshark`
  stack is ~134 MiB.
- The earlier full-toolset release remains available as tag
  `v2027.01.01-jz02-v30`; fresh installs should use this lean release.
- The device clock may show a stale date (e.g. Nov 2026) until NTP syncs over
  a working network connection.
- Reflashing generates new SSH host keys; clear the old key on the host with
  `ssh-keygen -R 172.16.0.1`.
- No 4G/LTE support and no web UI.
- Default password is `1`; change it with `passwd` before exposing the stick
  to an untrusted network.

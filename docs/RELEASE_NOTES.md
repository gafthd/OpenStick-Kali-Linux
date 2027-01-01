# Kali Rolling for JZ02_V30 — 2027-01-01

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
- **Rootfs:** 3 GiB sparse image (3.4 GiB partition), ~1.6 GiB free on first
  boot. The image is a lean baseline; install additional Kali tools with
  `kali-tools` or `apt` after flashing.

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
a34a0f8d556086b64255821e7aedbd797f0952d1f4642ae5d6e5778b9e558eb5  boot.bin
e6878788018a6dbf401682592c3be183a6f8b313ff6850d094b0db00eb6a1464  rootfs.bin
```

The same checksums are attached as `SHA256SUMS`. Verify with
`sha256sum -c SHA256SUMS` before flashing. See [FLASHING.md](../FLASHING.md)
for backup, flashing and first-boot instructions.

## Tested

- Clean build completed from the source tree (`NET_WEB=0`, `MODEM_TOOLS=0`): `BUILD_EXIT:0`.
- Flashed over EDL/fastboot to a JZ02_V30 and boot-tested:
  - `/proc/device-tree/model` reports `JZ02_V30 4G Modem Stick`, compatible
    `xiaoxun,jz02-v30`, booted with
    `msm8916-xiaoxun-jz02-v30-minimal.dtb`.
  - SSH `user`/`1` works on `172.16.0.1`, `sudo` works, Dropbear banner shows.
  - `fastfetch` and Kali zsh configuration work for `user` and `root`.
  - AmneziaWG packages/modules/binaries are absent.
  - First-boot machine ID and Dropbear host keys are generated on-device.
  - Wi-Fi defaults to off with empty STA credentials; only system
    NetworkManager profiles exist.
  - `msm-firmware-loader` reports `Result=success`; no failed systemd units.
- Regression-tested the Wi-Fi mode transition on the stick: booted with
  `WIFI_MODE='off'` (rfkill soft-blocked), then the first
  `net-ctl.sh set-sta ...` + `net-ctl.sh wifi sta` connected to a WPA2 network
  in about 11 seconds without a manual driver reload, and internet/DNS worked.
- Calibration partitions restored from the device's own EDL backup after
  flashing; the release contains no calibration data.

## Known notes

- The device clock may show a stale date (e.g. Nov 2026) until NTP syncs over
  a working network connection.
- Reflashing generates new SSH host keys; clear the old key on the host with
  `ssh-keygen -R 172.16.0.1`.
- No 4G/LTE support and no web UI.
- Default password is `1`; change it with `passwd` before exposing the stick
  to an untrusted network.

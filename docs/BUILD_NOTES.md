# Lean rootfs build notes (built 2027-01-01, released 2027-01-02)

These notes document the lean JZ02_V30 build that replaced the preinstalled
Kali toolset with an on-demand `kali-tools` installer. The earlier full-toolset
release (`v2027.01.01-jz02-v30`) remains available; this build is released as
`v2027.01.02-jz02-v30`. See [INSTALL.md](../INSTALL.md) for the user install
guide and [RELEASE_NOTES.md](RELEASE_NOTES.md) for asset checksums.

## Goal and decisions

- Target: appliance-first image with roughly **3.0 GB free** after the
  first-boot rootfs resize (the earlier image had ~1.6 GiB free).
- No offline tool bundle: the stick has network access through USB LAN or
  Wi-Fi, so tools are installed on demand with `apt` / `kali-tools`.
- No penetration-testing tools are preinstalled. The Kali identity stays:
  `kali-defaults`, `zsh`, `zsh-syntax-highlighting`, `zsh-autosuggestions`
  and `fastfetch` are kept for `root` and `user`.
- `kali-linux-headless` (~5.4 GiB) still does not fit the 3.4 GiB partition.

## Source changes

- `scripts/setup.sh`
  - Removed the installed Kali toolset; the base package list keeps only
    networking/SSH/runtime packages plus the Kali shell/identity packages.
    `openssh-sftp-server` is kept; `python3`, `curl`, `wget`, `rlwrap` are no
    longer pulled in by the image.
  - Added runtime trims: `/usr/share/i18n` (only used by `localedef`) and
    `/var/lib/dpkg/info/*.md5sums` (only used by `dpkg -V`).
  - Added `/usr/local/bin/kali-tools` with groups:
    - `basics`: `nmap tcpdump sqlmap hydra ffuf gobuster dirb`
    - `recon`: `nikto whatweb enum4linux-ng smbclient snmp onesixtyone ike-scan`
    - `pcap`: `tshark`
    - `exploits`: `exploitdb`
    - `all`: all of the above; `<package>...` passes arbitrary apt names.
    It runs `apt-get update`, installs with `--no-install-recommends`, cleans
    the apt cache/lists and refuses to start under 256 MiB free on `/usr`.
- `scripts/debootstrap.sh`
  - Lowered the content-size gate from `3006477107` (~2.8 GiB) to
    `ROOTFS_MAX_BYTES=419430400` (~400 MiB) and always prints the top
    consumers (`du -sh rootfs/*`).
- `scripts/build_gt.sh`
  - The lean rootfs no longer pulls `libc6-dev` transitively via the toolset.
    The script now installs `libconfig-dev` and `libc6-dev` temporarily in the
    chroot for the `gt` cross-build, and the existing package snapshot/purge
    step removes them again.
  - Passes chroot include/library paths explicitly so cross toolchains that
    do not map them into `--sysroot` (e.g. Arch/CachyOS
    `aarch64-linux-gnu-gcc`) can build/link `libusbgx` and `gt`. This also
    fixed a duplicated `CMAKE_C_FLAGS=-D...` line that silently dropped the
    `dist/usr/include` flag.
- `scripts/install_firmware.sh`, `scripts/build_gt.sh`
  - Export a complete `PATH` in chroot commands; `dpkg` refuses to run when
    `ldconfig`/`start-stop-daemon` are not in `PATH` (seen on Arch hosts).
- `scripts/build_images.sh`: comment updated for the 400 MiB gate.

## Measured results

Build host: privileged Debian 13 LXC (`kali-builder`, 8 cores, 8 GiB RAM),
`NET_WEB=0 MODEM_TOOLS=0 ./build.sh`, `BUILD_EXIT:0`.

| Metric | Earlier full-toolset build | Lean build |
| --- | --- | --- |
| Rootfs content bytes | 1,534,364,807 (~1.46 GiB) | 309,343,625 (~295 MiB) |
| Size gate | 3,006,477,107 (~2.8 GiB) | 419,430,400 (~400 MiB) |
| Installed dpkg packages | 597 | 210 |
| dpkg installed size | 1,428.5 MiB | 319.7 MiB |
| `rootfs.tgz` | — | 98,658,887 (~94 MiB) |
| `rootfs.bin` (sparse file) | 1,724,090,188 | 262,001,140 (~250 MiB) |
| Sparse chunks | 4,810 | 2,369 |
| `rootfs.bin` expanded | 3,221,225,472 (3 GiB) | 3,221,225,472 (3 GiB) |
| `rootfs/usr` / `rootfs/boot` (`du -sh`) | — | 285 MiB / 20 MiB (gate time) |
| Free after first-boot resize | ~1.6 GiB | **3,148,513,280 (~2.93 GiB / 3.15 GB)** |
| Free in 3 GiB `rootfs.raw` before resize | — | 2,797,830,144 (~2.61 GiB) |

The free-space figure was measured with `dumpe2fs` on the rootfs filesystem
inside `out/openstick-full_emmc.bin` at the partition offset: 873,975 blocks of
4 KiB total (3.33 GiB), 768,680 blocks free (3,148,513,280 bytes).

Largest removed packages by dpkg installed size (not present in the lean
image):

| Package | Size |
| --- | --- |
| `exploitdb` | 192.8 MiB |
| `libwireshark19` | 134.1 MiB |
| `john-data` | 75.6 MiB |
| `libicu78` | 38.0 MiB |
| `libruby3.3` | 32.5 MiB |
| `samba-libs` | 30.3 MiB |
| `libperl5.44` | 26.6 MiB |
| `nmap-common` | 22.9 MiB |
| `perl-modules-5.44` | 21.9 MiB |
| `whatweb` | 18.8 MiB |
| `john` | 17.9 MiB |
| `libavcodec63` | 16.4 MiB |
| `libcodec2-1.2` | 16.2 MiB |
| `ieee-data` | 16.1 MiB |
| `sqlmap` | 13.1 MiB |
| `python3.14-minimal` + `libpython3.14-stdlib` | 7.7 + 11.7 MiB |
| `ffuf` / `gobuster` | 9.4 / 8.6 MiB |

387 packages were removed in total (597 → 210).

## Artifact verification

Performed on the built tree before staging:

- DTB `model` = `JZ02_V30 4G Modem Stick`, `compatible` =
  `xiaoxun,jz02-v30 qcom,msm8916`.
- `aboot.mbn` contains the `xiaoxun,jz02-v30` profile/model strings.
- `boot.bin` extlinux points at
  `/dtbs/7.3.10-msm8916/qcom/msm8916-xiaoxun-jz02-v30-minimal.dtb` with kernel
  `7.3.10-msm8916`.
- No preinstalled tools (`nmap`, `sqlmap`, `msfconsole`, `exploitdb`,
  `tshark`, `netexec`, `hydra`, `ffuf`, `gobuster`, `john`, `whatweb`,
  `nikto`), no `python3`, no `ModemManager`/`ssreqd`, no AmneziaWG files.
- Sanitization: no `/etc/machine-id`, Dropbear host keys, `random-seed`,
  shell history or Wi-Fi STA profile; only the system NetworkManager profiles
  (`lan-bridge`, `lte`, `usb-port`, `usb-wan`) exist.
- No apt lists, compilers or build leftovers in the rootfs; `/usr/share/i18n`
  removed.
- `/usr/local/bin/kali-tools --help` works under qemu-user and passes `sh -n`.
- `release/SHA256SUMS` verifies all 8 fastboot assets.

## On-device verification

The lean release was flashed over EDL/fastboot to a JZ02_V30 and boot-tested
on 2027-01-02:

- `rootfs` flash took 954.405 s (`Writing 'rootfs' OKAY`; total 962.578 s);
  all other images and calibration restores returned `OKAY`/`Finished`.
- Board reports `JZ02_V30 4G Modem Stick` / `xiaoxun,jz02-v30`; kernel
  `7.3.10-msm8916`; extlinux points at
  `/dtbs/7.3.10-msm8916/qcom/msm8916-xiaoxun-jz02-v30-minimal.dtb`.
- SSH `user`/`1`, `sudo`, zsh 5.9.2 + Kali prompt and `fastfetch` work; no
  preinstalled tools/python3, no modem stack or AmneziaWG; `kali-tools --help`
  works; no failed systemd units; `msm-firmware-loader` `Result=success`.
- First-boot identity was generated on-device (absent from release
  `rootfs.bin`); Wi-Fi is `off` with no STA credentials.
- `df -B1 /` reported 3,097,391,104 bytes (~2.9 GiB / 3.1 GB) available of
  3,592,122,368 bytes (3.4 GiB partition), ~283 MiB used.
- The device clock initially showed Nov 2026 (no RTC) until NTP sync.

## Caveats

- A server restart interrupted the first rootfs write attempt; the documented
  EDL zero-`boot` recovery (64 MiB zeros to `boot`, reset, clean fastboot) and
  re-flash succeeded. Allow up to ~16 minutes for `Writing 'rootfs'`; it shows
  no progress while lk2nd writes the expanded 3 GiB image.
- Wi-Fi `off` → `sta` transition was regression-tested on the earlier
  full-toolset build, not re-run on the lean image after flashing (only the
  default `off` state was verified).
- `kali-tools` needs network connectivity to reach Kali apt mirrors, and apt
  package lists are cleaned after each install. Re-running `kali-tools` for
  other groups will re-download lists.
- `kali-tools all` includes large packages (`exploitdb` ~193 MiB and the
  `tshark` dependency chain ~200+ MiB); check `df -h /` before installing
  everything. The script's 256 MiB pre-check only guards the immediate apt
  operation, not future growth.
- The `gt` build headers (`libconfig-dev`, `libc6-dev`) are installed only
  temporarily during the build; the shipped package snapshot check ensures the
  final rootfs stays lean.

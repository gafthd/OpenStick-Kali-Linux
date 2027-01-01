# Third-party notices and redistribution notes

This repository distributes prebuilt images and flashing documentation for the JZ02_V30 MSM8916 device. It is
not affiliated with or endorsed by Kali Linux, Offensive Security, OpenStick,
Qualcomm, Xiaoxun, or the upstream projects below.

## Builder and source

- OpenStick Builder — MIT License, `LICENSE` in this repository.
- lk2nd — BSD-3-Clause; upstream: <https://github.com/msm8916-mainline/lk2nd>
- qhypstub — upstream: <https://github.com/msm8916-mainline/qhypstub>
- qtestsign — upstream: <https://github.com/msm8916-mainline/qtestsign>
- gadget-tools (`gt`) — upstream: <https://github.com/linux-usb-gadgets/gt>
- libusbgx — upstream: <https://github.com/linux-usb-gadgets/libusbgx>

## Image components

- **Kali GNU/Linux Rolling** packages, including Debian-derived software under
  their respective free-software licenses. Kali is a trademark of Offensive
  Security. Source packages are available from the Kali archive.
- **Linux kernel** (`linux-image-7.3.10-msm8916`) from
  <https://github.com/mrrdmr/linux-MSM8916> (GPL-2.0). The kernel package
  includes kernel modules; the AmneziaWG module and userspace tools are removed
  and not included in the image.
- **Device trees** — derived from the linux-MSM8916 tree. The JZ02_V30 binding
  follows the proposal in `msm8916-mainline/linux` PR 423
  (`msm8916-xiaoxun-jz02-v30.dts`).
- **MSM8916 firmware package** (`firmware-msm8916-openstick`) from the
  linux-MSM8916 releases; Wi-Fi NV calibration comes from each device's own
  `persist` partition and is not included in the release.
- **Bootloader blobs** in the release (`hyp.mbn`, `rpm.mbn`, `sbl1.mbn`,
  `tz.mbn` and the board `aboot.mbn`) originate from the OpenStick /
  MSM8916 toolchain and/or stock vendor firmware. Verify that you have the
  right to redistribute any vendor binary you publish; if not, link to the
  upstream source or instruct users to obtain it from their own device.

## Not included

- Qualcomm Firehose loader (`prog_emmc_firehose_8916.mbn`) — proprietary
  vendor loader; not included in this repository/release. Users obtain it
  from the OpenStick installer project or their own device package.
- Calibration partitions (`fsc`, `fsg`, `modem`, `modemst1`, `modemst2`,
  `persist`, `sec`) and full-eMMC images — device-specific; never redistribute.
- Any personal data or credentials.

## Warranty

The software and prebuilt images are provided “as is”, without warranty of any
kind. Flashing bootloaders and partition tables can brick a device. You are
responsible for backing up your own device and for complying with the licenses
of all third-party components.

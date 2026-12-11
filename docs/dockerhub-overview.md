# odi-gpon-cwmp

Read-only TR-069 (CWMP) client and GPON telemetry dashboard for RouterOS 7 containers (arm64), for a router whose fibre is on an ODI DFP-34X-2C2 GPON SFP stick running [odi-gpon-fw-mod](https://github.com/marfillaster/odi-gpon-fw-mod).

With the ISP's ONT replaced by the stick, nothing reports the line to the ISP's management server (ACS), so ISP apps show no signal or temperature. This container informs the ACS with your stock ONT's identity and the stick's live optics, only while the stick holds the fibre, and refuses every change the ACS asks for. It also serves a LAN dashboard: TR-069 status, the ACS exchange log, and 24-hour/week/month/year GPON optical graphs.

Source, install script and documentation: https://github.com/marfillaster/odi-gpon-cwmp

## Dashboard

![odi-gpon-cwmp dashboard](https://raw.githubusercontent.com/marfillaster/odi-gpon-cwmp/main/docs/dashboard-screenshot.png)

## Tags

- `v1`: linux/arm64

Tags are fixed versions. There is no `latest`, so a router keeps the image you installed until you upgrade it.

## Quick start

On an arm64 RouterOS 7 device with the container package and external storage:

```routeros
/container config set registry-url=https://registry-1.docker.io tmpdir=usb1-part2/tmp
```

Then edit and import [`routeros/install.rsc`](https://github.com/marfillaster/odi-gpon-cwmp/blob/main/routeros/install.rsc): it pulls this image (`:local remoteImage "docker.io/marfillaster/odi-gpon-cwmp:v1"`) and sets up the TR-069 VLAN, NAT, firewall, state script and container. It is idempotent, so you can import it again after changing a value. The README explains how to read your ONT's TR-069 values, including scripts for the Skyworth GN630V.

All configuration, passwords included, comes from the RouterOS container env list `cwmp-envs`. The image holds none.

## Contents and licences

- OpenWrt `25.12.6` `armsr-armv8` root filesystem (`docker.io/openwrt/rootfs:armsr-armv8-v25.12.6`) with the OpenWrt packages `ucode`, `curl` and `uhttpd`: their own licences, mostly GPL-2.0, sources from the [OpenWrt project](https://openwrt.org/).
- `gpontelemetry` from [gpon-telemetry](https://github.com/marfillaster/gpon-telemetry) (MIT).
- `cwmpd`, `cwmpd-connreq` and the dashboard from [odi-gpon-cwmp](https://github.com/marfillaster/odi-gpon-cwmp) (MIT).

The image labels record the source commit, the gpon-telemetry commit and the OpenWrt rootfs layer digest.

# odi-gpon-cwmp

Read-only TR-069 (CWMP) client and GPON telemetry dashboard in a small OpenWrt `arm64` container for RouterOS 7, built to pair with an ODI GPON SFP stick running [marfillaster/odi-gpon-fw-mod](https://github.com/marfillaster/odi-gpon-fw-mod).

When you replace an ISP ONT (such as a Skyworth GN630V) with a GPON SFP stick, the ISP's subscriber app stops receiving optical power, transceiver temperature, and connected-device counts because nothing informs the ISP's ACS over the TR-069 VLAN. This container restores that reporting without handing remote control back to the ISP, and folds GPON optical history graphs into the same LAN dashboard.

## Dashboard

![odi-gpon-cwmp dashboard: TR-069 status, configuration, ACS exchange log and GPON history (serial, addresses and LAN hosts redacted)](docs/dashboard-screenshot.png)

## What it does

- **Read-only TR-098 CWMP client (`cwmpd` + `cwmpd-connreq`):**
  - Informs the ISP's ACS with your stock ONT's identity (TR-098 `InternetGatewayDevice.` root, WAN counters, LAN hosts) using live optics and uptime from the stick's `:8080` telemetry JSON. Optics are reported under Skyworth's vendor object `X_SKYW_WANPONInterfaceConfig.*`, so other ISP/ONT combinations need that part of the data model in `src/cwmpd.uc` adapted.
  - Reports **only while the stick reports PON state `O5`** (retries every 60 s otherwise), so swapping the fiber back to the stock ONT never causes two devices to inform with the same serial.
  - Refuses all ISP-initiated changes: `SetParameterValues` gets fault `9003` with every parameter marked `9008` (non-writable); `Download`, `Upload`, `Reboot`, `FactoryReset`, `AddObject`, `DeleteObject`, `ScheduleInform` and the other transfer methods get `9001`.
  - Passes ACS credentials to `curl` over stdin (`-K -`), never on disk or in `argv`, and redacts password-like parameters in `/tmp/cwmp/rpc.log`.
  - Resolves the ACS hostname against the TR-069 VLAN's DHCP-provided DNS servers (many ISP ACS endpoints resolve to management-only IPs unreachable via public DNS).
- **Combined LAN dashboard (`uhttpd` on port 80):**
  - TR-069 status, last/next inform time, connection-request outcomes, active configuration (passwords omitted), and the last 300 lines of the redacted ACS RPC log.
  - Live stick telemetry via `/cgi-bin/stick` and 24-hour / week / month / year GPON optical power and temperature graphs.
  - Runs `gpontelemetry poll` (from [marfillaster/gpon-telemetry](https://github.com/marfillaster/gpon-telemetry)) every 5 minutes inside the container, writing 24 h raw samples plus 30 min / 2 h / daily rollups to `/data/gpon/`.
- **Footprint:** ~18.6 MiB image tarball.

Tested on a MikroTik RB5009 (RouterOS 7) with an ODI DFP-34X-2C2 stick on Converge (Philippines), reporting as the Skyworth GN630V that Converge supplies.

## Architecture

```text
  ODI SFP stick (:8080 JSON) <── HTTP GET ── [ odi-gpon-cwmp container (192.168.88.5) ]
                                                 ├── uhttpd :80      (LAN dashboard)
  RouterOS (RB5009 / arm64)                      ├── gpontelemetry   (5 min poll -> /data/gpon/)
   ├── br-mgmt (TR-069 VLAN, stock CPE MAC)      ├── cwmpd           (TR-069 client -> ACS)
   │    ├── DHCP lease in routing table tr069    └── cwmpd-connreq   (:7547 Digest listener)
   │    ├── srcnat masquerade 192.168.88.5 -> br-mgmt
   │    ├── dstnat tcp/7547 on br-mgmt -> 192.168.88.5:7547
   │    └── forward drop of all other new inbound traffic from br-mgmt
   └── scheduler cwmp-state (1m) ── writes /data/state.txt (VLAN IP, DNS, WAN counters, DHCP leases)
```

Keep port 80 LAN-only: the dashboard serves `/tr069/rpc.log`, `/tr069/config.json`, and `/state.txt` (which lists LAN DHCP leases). Only the connection-request port (`7547`) is forwarded from the TR-069 VLAN.

## Prerequisites

1. **Modded ODI stick** serving read-only telemetry JSON on `:8080` ([marfillaster/odi-gpon-fw-mod](https://github.com/marfillaster/odi-gpon-fw-mod)), reachable from the router's LAN bridge (for example `http://192.168.1.1:8080/`).
2. **RouterOS 7 (`arm64`)** with the `container` package enabled and external/USB storage (e.g. `usb1-part2`).
3. **Stock ONT TR-069 parameters** extracted from your ISP ONT's config/romfile:
   - TR-069 VLAN ID, CPE MAC address on that VLAN, and the management subnet covering the ACS and management DNS servers.
   - ACS URL, ACS username/password, connection-request username/password/port/path, periodic inform interval.
   - `DeviceId` fields (`Manufacturer`, `OUI`, `ProductClass`, `SerialNumber`, `HardwareVersion`, `SoftwareVersion`) and `CWMP_WANS` numbering.
   
   See [Getting the TR-069 values](#getting-the-tr-069-values).

## Getting the TR-069 values

`install.rsc` needs the stock ONT's own TR-069 settings, so the ACS sees the device it provisioned. They include the ACS and connection-request passwords and the ONT's GPON serial: keep them out of anything you publish, and add the two passwords over SSH only.

### Skyworth GN630V on its stock firmware

There is one script for each firmware the GN630V can run. Both print the same `install.rsc` lines, plus the two password commands.

The stock firmware has no shell. [marfillaster/gn630v-stock-mod](https://github.com/marfillaster/gn630v-stock-mod) adds SSH to it, and with that, [scripts/gn630v-tr069-values-stock.sh](scripts/gn630v-tr069-values-stock.sh) reads every value from the ONT's live configuration with the stock `tcapi` tool:

```sh
ssh admin@<ONT LAN address> sh -s < scripts/gn630v-tr069-values-stock.sh
```

On the tested unit it prints:

```text
# install.rsc values from GN630V V1.0.0.1 (keep private)
:local tr069VlanId    100
:local tr069Mac       "<MAC of the TR-069 WAN interface>"
:local acsUrl         "<ACS URL>"
:local acsUser        "<ACS username>"
:local connreqUser    "<connection-request username>"
:local connreqPort    "7547"
:local connreqPath    "/tr69"
:local periodicSec    "3600"
:local manufacturer   "SKYWORTH"
:local oui            "001A9A"
:local productClass   "GN630V"
:local serialNumber   "<GPON serial>"
:local hwVersion      "V1.0"
:local swVersion      "V1.0.0.1"
:local wansSpec       "1.1:TR069:R:100:1,2.1:INTERNET:R:10:2,2.2:INTERNET:B:10:3"
# acsSubnet: see the README (the DNS servers of the TR-069 VLAN lease)
# Passwords, for /container envs over SSH:
/container envs add list=cwmp-envs key=CWMP_ACS_PASSWORD value="<ACS password>"
/container envs add list=cwmp-envs key=CWMP_CONNREQ_PASSWORD value="<connection-request password>"
```

Where each value comes from, for reading them by hand (`/userfs/bin/tcapi get <node> <attribute>`):

| `install.rsc` / env | `tcapi` node and attribute |
|---|---|
| `acsUrl`, `acsUser`, `CWMP_ACS_PASSWORD` | `Cwmp_Entry` `acsUrl`, `acsUserName`, `acsPassword` |
| `connreqUser`, `CWMP_CONNREQ_PASSWORD`, `connreqPort`, `connreqPath` | `Cwmp_Entry` `conReqUserName`, `conReqPassword`, `conReqPort`, `conReqPath` |
| `periodicSec` | `Cwmp_Entry` `periodInterval` (`periodActive` is on/off) |
| `oui`, `productClass`, `serialNumber` | `DeviceInfo_devParaDynamic` `ManufacturerOUI`, `ProductClass`, `SerialNum` |
| `manufacturer`, `hwVersion`, `swVersion` | `DeviceInfo_devParaStatic` `Manufacturer`, `CustomerHWVersion`, `CustomerSWVersion` |
| `wansSpec`, `tr069VlanId` | each active `Wan_PVC<p>_Entry<e>`: `tr69_wanidx`.`tr69_entryidx`:`ServiceList`:first letter of `WanMode`:`VLANID`:`IFIdx`; the TR-069 VLAN is the `VLANID` of the entry whose `ServiceList` is `TR069` |
| `tr069Mac` | `HWaddr` of that entry's interface, `nas<p>_<e>` (`ifconfig`) |

`wansSpec` must list every active WAN connection as the stock firmware numbers them, bridged ones included: the ACS knows the ONT by that numbering.

### Skyworth GN630V running AlphaWRT

AlphaWRT never writes the stock partitions, so the stock settings are still in flash. [scripts/gn630v-tr069-values-alphawrt.uc](scripts/gn630v-tr069-values-alphawrt.uc) reads them with AlphaWRT's `ucode` and prints the same lines:

```sh
ssh root@<AlphaWRT address> ucode - < scripts/gn630v-tr069-values-alphawrt.uc
```

Where it reads each value:

| Value | Source on AlphaWRT |
|---|---|
| ACS, connection request, periodic inform, serial, WAN connections | the `romfile` partition, the stock configuration as gzip XML: `<Cwmp><Entry>`, `<GPON><ONU>` and `<Wan>`, with the attribute names in the table above |
| `oui`, `productClass` | the production-line block of the `reservearea` partition: 64-byte fields 0x80 and 0x40 bytes before the serial |
| `swVersion` | the customer version in the stock bank's firmware header (offset 0x30) |
| `tr069Mac` | the base MAC (`eth0`), which the stock TR-069 WAN used on the tested unit |
| `manufacturer`, `hwVersion` | fixed `SKYWORTH` and `V1.0`: in the stock firmware they sit in its compressed root file system, which AlphaWRT cannot read |

On the tested unit both scripts printed the same 17 values: the stock one from the running stock firmware, the AlphaWRT one from the same unit's partitions.

### Other ONTs

Look for the same TR-098 settings in the ONT's configuration or romfile export: the ACS URL and credentials, the connection-request settings, the TR-069 WAN connection and its VLAN, and the `DeviceId` fields the ONT informs with. Names vary by vendor.

### `acsSubnet`

The ACS hostname usually resolves only through the TR-069 VLAN's own DNS servers, to an address on the ISP's management network. After the first import, the lease on the TR-069 VLAN shows those DNS servers:

```routeros
/ip dhcp-client print detail where name=tr069-client
```

Set `acsSubnet` to the subnet `primary-dns` and `secondary-dns` are in, and import `install.rsc` again (it is idempotent). Once the container runs, the dashboard's Status table shows the ACS address it resolved. If that address is outside `acsSubnet`, widen it.

## Image

`docker.io/marfillaster/odi-gpon-cwmp:v1` (linux/arm64) is published on [Docker Hub](https://hub.docker.com/r/marfillaster/odi-gpon-cwmp), and `install.rsc` pulls it by default. Tags are fixed versions (`v1`, `v2`, …): there is no moving `latest`, so a router that reboots unattended keeps running the image you installed.

The image contains:

- the OpenWrt `25.12.6` `armsr-armv8` root filesystem (`docker.io/openwrt/rootfs:armsr-armv8-v25.12.6`, layer `sha256:62acdff424db886448b48b68e40b7f68cc21e816a736049bfcc67aa27b607a7a`) with the OpenWrt packages `ucode`, `curl` and `uhttpd`. These are under their own licences, mostly GPL-2.0; their sources are published by the [OpenWrt project](https://openwrt.org/) for that release;
- `gpontelemetry` from [marfillaster/gpon-telemetry](https://github.com/marfillaster/gpon-telemetry) (MIT);
- this repository's `cwmpd`, `cwmpd-connreq`, entrypoint and dashboard (MIT).

Its labels record where each part came from: `org.opencontainers.image.revision` (this repository's commit), `io.github.marfillaster.gpon-telemetry-revision`, `org.opencontainers.image.base.name` and `io.github.marfillaster.openwrt-rootfs-layer`. It holds no configuration: everything, including the passwords, comes from the router's `cwmp-envs`.

Only arm64 RouterOS devices are covered (the OpenWrt base is `armsr-armv8`).

## Build (optional)

Build it yourself instead of pulling the published image. Requires `docker`, `podman`, or macOS Apple `container` (auto-detected).

```sh
./build.sh
```

This fetches and SHA-256 verifies the pinned OpenWrt `25.12.6` (`armsr-armv8`) rootfs layer, tests and cross-builds `gpontelemetry` (`linux/arm64`) from `marfillaster/gpon-telemetry`, builds the `linux/arm64` image, and exports a RouterOS-importable Docker-archive tarball to `dist/odi-gpon-cwmp-v1.tar`.

Options:

| Flag | Purpose |
|------|---------|
| `--tag <tag>` | Image tag (default: `v1`). |
| `--out-dir <dir>` | Output directory (default: `./dist`). |
| `--gpon-telemetry <dir>` | Build `gpontelemetry` from a local checkout instead of cloning from GitHub. |
| `--gpon-telemetry-ref <ref>` | Git branch/tag to clone from `gpon-telemetry` (default: `main`). |
| `--upload <host:path>` | `scp` the tarball to the router right after building (e.g. `rb5009:usb1-part2/odi-gpon-cwmp-v1.tar`). |
| `--runtime <name>` | Force `docker`, `podman`, or `container`. |

## Install on RouterOS

### 1. Let the router pull the image

`install.rsc` adds the container from `docker.io/marfillaster/odi-gpon-cwmp:v1` (`remoteImage`). The router must resolve and reach `registry-1.docker.io`, and needs a registry and a download directory on external storage, if they are not set already:

```routeros
/container config set registry-url=https://registry-1.docker.io tmpdir=usb1-part2/tmp
```

To use an image you built instead, set `remoteImage` to `""` and upload the tarball:

```sh
scp dist/odi-gpon-cwmp-v1.tar router:usb1-part2/odi-gpon-cwmp-v1.tar
```

### 2. Edit `routeros/install.rsc`

Copy [routeros/install.rsc](routeros/install.rsc) and fill in the configuration variables at the top:

- Storage path, LAN bridge, static container IP (outside your LAN DHCP pool), gateway, DNS, and optional `.lan` hostname (`cwmp.lan`).
- Your SFP interface (`sfp-sfpplus1`), WAN VLAN interface and DHCP client name, and stick telemetry URL (`http://192.168.1.1:8080/`).
- Your ISP TR-069 VLAN ID, stock CPE MAC, management ACS/DNS subnet, and non-secret `CWMP_*` parameters.

The script refuses to run while any `REPLACE_WITH_*` placeholder is left. It is idempotent: it looks up each object by name or comment, creates it only if missing, and otherwise updates it to the configured values. To change a setting later, edit the variable and import the script again. It leaves an existing container unchanged (see [Upgrading](#upgrading)), and env changes apply when the container next restarts.

Every RouterOS command in both scripts passes `/import dry-run` on RouterOS 7.25, but the scripts have not been imported end to end on a fresh router, so read each step before importing. The TR-069 VLAN drop rule goes before the defconf `drop all from WAN not DSTNATed` rule. If your firewall has no such rule, the script appends it and prints a reminder to move it. If your router already has a TR-069 VLAN interface or bridge under other names, adapt step 1 rather than creating a second one.

Upload and import it:

```sh
scp routeros/install.rsc router:odi-gpon-cwmp-install.rsc
ssh router '/import file-name=odi-gpon-cwmp-install.rsc'
```

### 3. Add the two password environment variables over SSH

Passwords are kept out of `install.rsc`. Add them directly to `cwmp-envs` on the router:

```routeros
/container envs add list=cwmp-envs key=CWMP_ACS_PASSWORD value="<your-acs-password>"
/container envs add list=cwmp-envs key=CWMP_CONNREQ_PASSWORD value="<your-connreq-password>"
```

### 4. Wait for extraction, run `cwmp-state`, and start the container

```routeros
/system script run cwmp-state
/container print where name=odi-gpon-cwmp   # wait until stopped (not extracting)
/container start [find name=odi-gpon-cwmp]
```

### 5. Verify

Wait ~10–60 seconds (if the container starts before `veth-cwmp` finishes bridging, `cwmpd` retries after 60 s), then check:

```sh
# RouterOS container logs (unbuffered stderr)
ssh router '/log print where topics~"container" and message~"cwmp"'

# Dashboard and endpoints (replace with your container IP or cwmp.lan)
curl -s http://cwmp.lan/tr069/status.json
curl -s http://cwmp.lan/cgi-bin/stick
```

Open `http://cwmp.lan/` (or `http://<container-ip>/`) in a browser. `status.json` should show `"ok": true` with `"events": [ "1 BOOT" ]` and `config.json` should show the resolved `acs_ip`.

### Migrating history from `gpon-telemetry`

If you previously ran [marfillaster/gpon-telemetry](https://github.com/marfillaster/gpon-telemetry) (`gponserve`), copy `gpon.0.txt`, `gpon-week.0.txt`, `gpon-month.0.txt`, and `gpon-year.0.txt` into `<storageRoot>/cwmp/gpon/` before starting `odi-gpon-cwmp` so the graphs continue without a gap, then retire `gponserve` and its RouterOS scheduler/logging rule.

## Environment variables

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `CWMP_ENABLED` | no | `1` | Set `0` to disable ACS reporting while keeping the dashboard and GPON history running. |
| `CWMP_ACS_URL` | yes | — | ISP ACS endpoint URL. |
| `CWMP_ACS_USERNAME` | yes | — | ACS HTTP Digest username. |
| `CWMP_ACS_PASSWORD` | yes | — | ACS HTTP Digest password. |
| `CWMP_CONNREQ_USERNAME` | yes | — | Connection-request HTTP Digest username (often the ONT serial). |
| `CWMP_CONNREQ_PASSWORD` | yes | — | Connection-request HTTP Digest password. |
| `CWMP_CONNREQ_PORT` | no | `7547` | Connection-request listen port. |
| `CWMP_CONNREQ_PATH` | no | `/tr69` | Connection-request HTTP path. |
| `CWMP_PERIODIC_ENABLE` | no | `1` | Enable periodic informs (`1`/`0`). |
| `CWMP_PERIODIC_INTERVAL` | no | `3600` | Periodic inform interval in seconds. |
| `CWMP_MANUFACTURER` | yes | — | Stock `DeviceId.Manufacturer`. |
| `CWMP_OUI` | yes | — | Stock `DeviceId.OUI` (6 hex chars). |
| `CWMP_PRODUCT_CLASS` | yes | — | Stock `DeviceId.ProductClass`. |
| `CWMP_MODEL` | no | `CWMP_PRODUCT_CLASS` | `DeviceInfo.ModelName`. |
| `CWMP_SERIAL` | yes | — | Stock `DeviceId.SerialNumber` and `X_SKYW_GPONSN`. |
| `CWMP_HARDWARE_VERSION` | no | `""` | `DeviceInfo.HardwareVersion`. |
| `CWMP_SOFTWARE_VERSION` | yes | — | `DeviceInfo.SoftwareVersion`. |
| `CWMP_WANS` | yes | — | Comma-separated `<wanIdx>.<entryIdx>:<TR069\|INTERNET>:<R\|B>:<vid>:<ifIdx>` matching stock WAN numbering. |
| `CWMP_STICK_URL` | no | `http://192.168.1.1:8080/` | Stick telemetry JSON URL. |
| `CWMP_STATE_FILE` | no | `/data/state.txt` | Path to the RouterOS-written runtime state file. |
| `GPON_JSON_URL` | no | `CWMP_STICK_URL` | Telemetry JSON URL passed to `gpontelemetry poll`. |

## Upgrading

RouterOS does not allow changing the image of an existing container, so an upgrade replaces the container and keeps `cwmp-envs` and `cwmp-mounts` (and with them the GPON history on `/data`):

```routeros
/container stop [find name=odi-gpon-cwmp]
# wait until it shows as stopped (S) in /container print; remove fails while it is still stopping
/container remove [find name=odi-gpon-cwmp]
/container add remote-image=docker.io/marfillaster/odi-gpon-cwmp:v2 interface=veth-cwmp envlists=cwmp-envs mountlists=cwmp-mounts root-dir=/usb1-part2/odi-gpon-cwmp hostname=cwmp dns=192.168.88.1 logging=yes start-on-boot=yes name=odi-gpon-cwmp comment="TR-069 client and GPON dashboard"
```

For an image you built, upload its tarball and use `file=usb1-part2/odi-gpon-cwmp-v2.tar` instead of `remote-image=`. Set `remoteImage` (or `tarFile`) in your copy of `install.rsc` to match, so a later re-import keeps the same image. Wait for the download and extraction to finish, then `/container start [find name=odi-gpon-cwmp]`.

## Uninstall

Import [routeros/uninstall.rsc](routeros/uninstall.rsc). It skips anything already removed, so it is safe to run again. Persistent files under `<storageRoot>/cwmp/` are left on disk; delete them manually if you do not need the history.

## Related repositories

- [marfillaster/odi-gpon-fw-mod](https://github.com/marfillaster/odi-gpon-fw-mod) — ODI DFP-34X-2C2 firmware mod builder that provides the `:8080` telemetry JSON endpoint and upgraded Dropbear SSH.
- [marfillaster/gpon-telemetry](https://github.com/marfillaster/gpon-telemetry) — Standalone GPON optical dashboard that also works against unmodified stock sticks via the Boa web UI.

## License

[MIT](LICENSE).

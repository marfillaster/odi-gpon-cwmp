// Print the routeros/install.rsc values from a Skyworth GN630V running AlphaWRT
// (https://github.com/idiazraz/gn630v-alphawrt). AlphaWRT never writes the stock
// partitions, so the stock settings are still there to read:
//   romfile       the stock configuration, gzip XML: <Cwmp><Entry> (ACS, connection
//                 request, periodic inform), <GPON><ONU> (serial), <Wan> (WAN entries)
//   reservearea   the production-line block: ProductClass and OUI, the 64-byte
//                 fields 0x80 and 0x40 bytes before the serial
//   stock bank    its firmware header: the customer (software) version at 0x30
//
//   ssh root@<AlphaWRT address> ucode - < scripts/gn630v-tr069-values-alphawrt.uc
//
// The output includes the ACS and connection-request passwords and the ONT's
// GPON serial: keep it private, and paste the two passwords over SSH only.
// GN630V_ROMFILE, GN630V_RESERVEAREA, GN630V_BANKS (space-separated) and
// GN630V_BASE_MAC_FILE point it at partition dumps instead, for testing.

'use strict';

let fs = require('fs');

// Not readable from AlphaWRT (they sit in the stock firmware's compressed root
// file system); these are the GN630V's stock values.
const MANUFACTURER = 'SKYWORTH';
const HARDWARE_VERSION = 'V1.0';

function mtd(name) {
	for (let l in split(fs.readfile('/proc/mtd') ?? '', '\n')) {
		let m = match(l, /^mtd([0-9]+): [0-9a-f]+ [0-9a-f]+ "([^"]+)"/);
		if (m && m[2] == name) return '/dev/mtd' + m[1] + 'ro';
	}
	return null;
}

function unesc(s) {
	s = replace(s ?? '', /&lt;/g, '<');
	s = replace(s, /&gt;/g, '>');
	s = replace(s, /&quot;/g, '"');
	s = replace(s, /&apos;/g, "'");
	return replace(s, /&amp;/g, '&');
}

function attrs(tag) {
	let a = {};
	for (let m in match(tag, /([A-Za-z0-9_]+)="([^"]*)"/g) ?? [])
		a[m[1]] = unesc(m[2]);
	return a;
}

function section(xml, name) {
	let i = index(xml, '<' + name + '>');
	if (i < 0) return null;
	let j = index(substr(xml, i), '</' + name + '>');
	return j < 0 ? null : substr(xml, i, j);
}

function entry(xml, name, tag) {
	let s = section(xml, name);
	let m = s ? match(s, regexp('<' + tag + '[0-9]*[[:space:]]([^>]*)/?>')) : null;
	return m ? attrs(m[1]) : {};
}

function printable(s) {
	let m = match(s ?? '', /^([ -~]+)/);
	return m ? m[1] : '';
}

function fail(msg) {
	warn('gn630v-tr069-values: ', msg, '\n');
	exit(1);
}

let romfile = getenv('GN630V_ROMFILE') ?? mtd('romfile');
let reservearea = getenv('GN630V_RESERVEAREA') ?? mtd('reservearea');
let banks = getenv('GN630V_BANKS') ? split(getenv('GN630V_BANKS'), ' ') : [ mtd('kernel'), mtd('kernel_b') ];
let macfile = getenv('GN630V_BASE_MAC_FILE') ?? '/sys/class/net/eth0/address';

if (!romfile) fail('no romfile partition: is this a GN630V?');
let p = fs.popen(sprintf("gunzip -c < '%s' 2>/dev/null", romfile));
let xml = p.read('all');
p.close();
if (!length(xml)) fail('cannot read the stock configuration from ' + romfile);

let c = entry(xml, 'Cwmp', 'Entry');
let serial = entry(xml, 'GPON', 'ONU').SerialNumber ?? '';

// the stock WAN connections: one <EntryN> per connection under each <PVCN> in <Wan>
let wans = [], vid = null;
for (let m in match(section(xml, 'Wan') ?? '', /<Entry[0-9]*[[:space:]]([^>]*)\/?>/g) ?? []) {
	let a = attrs(m[1]);
	if (a.Active != 'Yes' || !a.ServiceList) continue;
	push(wans, sprintf('%s.%s:%s:%s:%s:%s', a.tr69_wanidx ?? '?', a.tr69_entryidx ?? '?', a.ServiceList,
		substr(a.WanMode ?? '?', 0, 1), a.VLANID ?? '?', a.IFIdx ?? '?'));
	if (a.ServiceList == 'TR069' && vid == null) vid = a.VLANID;
}

let oui = '', product_class = '';
if (reservearea && serial) {
	let f = fs.open(reservearea);
	let d = f ? f.read('all') : '';
	if (f) f.close();
	let i = index(d, serial);
	if (i >= 0x80) {
		product_class = printable(substr(d, i - 0x80, 64));
		oui = printable(substr(d, i - 0x40, 64));
	}
}

// the stock bank is the one whose header is not AlphaWRT's
let sw = '';
for (let b in banks) {
	let f = b ? fs.open(b) : null;
	if (!f) continue;
	let h = f.read(0x50);
	f.close();
	let ver = trim(split(substr(h, 0x10, 0x20), '\0')[0]);
	if (substr(h, 0, 4) == 'HDR2' && !match(ver, /^AlphaWRT/))
		sw = trim(split(substr(h, 0x30, 0x20), '\0')[0]);
}

let mac = trim(fs.readfile(macfile) ?? '');

print(sprintf('# install.rsc values from GN630V %s via AlphaWRT (keep private)\n', sw));
print(sprintf(':local tr069VlanId    %s\n', vid ?? 'REPLACE_NO_TR069_WAN'));
print(sprintf(':local tr069Mac       "%s"\n', length(mac) ? uc(mac) : 'REPLACE_WITH_TR069_WAN_MAC'));
print(sprintf(':local acsUrl         "%s"\n', c.acsUrl ?? ''));
print(sprintf(':local acsUser        "%s"\n', c.acsUserName ?? ''));
print(sprintf(':local connreqUser    "%s"\n', c.conReqUserName ?? ''));
print(sprintf(':local connreqPort    "%s"\n', c.conReqPort ?? '7547'));
print(sprintf(':local connreqPath    "%s"\n', c.conReqPath ?? '/tr69'));
print(sprintf(':local periodicSec    "%s"\n', c.periodInterval ?? '3600'));
print(sprintf(':local manufacturer   "%s"\n', MANUFACTURER));
print(sprintf(':local oui            "%s"\n', oui));
print(sprintf(':local productClass   "%s"\n', product_class));
print(sprintf(':local serialNumber   "%s"\n', serial));
print(sprintf(':local hwVersion      "%s"\n', HARDWARE_VERSION));
print(sprintf(':local swVersion      "%s"\n', sw));
print(sprintf(':local wansSpec       "%s"\n', join(',', wans)));
if ((c.periodActive ?? 'Yes') != 'Yes')
	print(sprintf('# note: periodic inform is off on the ONT (periodActive=%s)\n', c.periodActive));
if ((c.CwmpTR181 ?? 'No') != 'No')
	print('# note: the ONT uses the TR-181 data model; odi-gpon-cwmp speaks TR-098 only\n');
print('# tr069Mac is the base MAC (eth0), which the stock TR-069 WAN used on the tested unit\n');
print('# acsSubnet: see the README (the DNS servers of the TR-069 VLAN lease)\n');
print('# Passwords, for /container envs over SSH:\n');
print(sprintf('/container envs add list=cwmp-envs key=CWMP_ACS_PASSWORD value="%s"\n', c.acsPassword ?? ''));
print(sprintf('/container envs add list=cwmp-envs key=CWMP_CONNREQ_PASSWORD value="%s"\n', c.conReqPassword ?? ''));

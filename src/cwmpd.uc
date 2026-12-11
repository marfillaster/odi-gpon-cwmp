#!/usr/bin/ucode
// cwmpd (RouterOS container variant): the alphawrt-cwmp TR-069 client, run in
// an OpenWrt container on the router while a GPON SFP stick is the ONT.
//
// Differences from the AlphaWRT package (same SOAP, data model and refusals):
//   - configuration (ACS URL and credentials, connection request, periodic
//     inform, DeviceId, WAN numbering) comes from environment variables set in
//     the RouterOS container env list, not from the stock partitions;
//   - optics, PON state and uptime come from the stick's telemetry JSON
//     (CWMP_STICK_URL);
//   - the TR-069 VLAN is terminated by RouterOS (its DHCP client on VLAN 100):
//     a RouterOS script writes the lease address, DNS servers, LAN hosts and
//     WAN counters to CWMP_STATE_FILE; RouterOS masquerades this container's
//     ACS traffic out VLAN 100 and forwards connection requests to it;
//   - it reports only while the stick holds the fibre (PON state O5), so it
//     never reports as the same device at the same time as the GN630V.
//
// Original header:
// cwmpd: minimal TR-069 (CWMP) client for the GN630V running AlphaWRT.
//
// Informs the ISP's management server (ACS) as the stock Skyworth GN630V
// (TR-098 InternetGatewayDevice root, stock DeviceId), so the ISP's app and
// support tools see live fibre telemetry: GPON optics from omci.agent, LAN
// hosts, uptime, CPU and WAN counters.
//
// All CWMP settings and the DeviceId are read from the stock partitions
// (cwmp/stock.uc): ACS URL and credentials, connection-request settings and
// periodic inform from the stock romfile, identity from reservearea and the
// bank A header. The only local setting is cwmp.main.enabled.
//
// ISP-initiated changes are always refused: SetParameterValues (every
// parameter is read-only), Download, Reboot, FactoryReset, Add/DeleteObject,
// ... get a fault. Every ACS request is logged (password-like values
// redacted) in /tmp/cwmp/rpc.log. HTTP is done by curl; the ACS credential is
// passed on curl's stdin and never written to disk.

'use strict';

let fs = require('fs');
let math = require('math');

function min(a, b) { return a < b ? a : b; }
function round(x) { return int(x < 0 ? x - 0.5 : x + 0.5); }
function pad(n) { return sprintf('%02d', n); }

function time_iso() {
	let t = gmtime();
	return sprintf('%04d-%s-%sT%s:%s:%sZ', t.year, pad(t.mon), pad(t.mday), pad(t.hour), pad(t.min), pad(t.sec));
}


const RUN = '/tmp/cwmp';
const IFACE = 'tr069';
const LOG = RUN + '/rpc.log';
const LOG_MAX = 262144;

let cfg = {};
let last_err = null;
let state = { retry: 0 };
let once = false;
let dry = false;

for (let a in ARGV) {
	if (a == '--once') once = true;
	if (a == '--dry-run') dry = true;
}

let cache = {};



function syslog(msg) {
	// no syslogd in the container: RouterOS captures stdout (logging=yes)
	warn(time_iso(), ' cwmpd: ', msg, '\n');
}

function env(k, d) { let v = getenv(k); return (v == null || v == '') ? d : v; }

function load_cfg() {
	cfg = {
		enabled: env('CWMP_ENABLED', '1') == '1', iface: IFACE,
		url: env('CWMP_ACS_URL', ''), username: env('CWMP_ACS_USERNAME', ''), password: env('CWMP_ACS_PASSWORD', ''),
		interval: +env('CWMP_PERIODIC_INTERVAL', '3600') || 3600, periodic_enable: env('CWMP_PERIODIC_ENABLE', '1') == '1',
		connreq_path: env('CWMP_CONNREQ_PATH', '/tr69'), connreq_port: +env('CWMP_CONNREQ_PORT', '7547'),
		connreq_user: env('CWMP_CONNREQ_USERNAME', ''),
		manufacturer: env('CWMP_MANUFACTURER', ''), oui: env('CWMP_OUI', ''), product_class: env('CWMP_PRODUCT_CLASS', ''),
		serial: env('CWMP_SERIAL', ''), model: env('CWMP_MODEL', env('CWMP_PRODUCT_CLASS', '')),
		hw: env('CWMP_HARDWARE_VERSION', ''), sw: env('CWMP_SOFTWARE_VERSION', ''),
		description: '', acs_ip: null,
		stick_url: env('CWMP_STICK_URL', 'http://192.168.1.1:8080/'),
		state_file: env('CWMP_STATE_FILE', '/data/state.txt'),
		wans: [], mgmt: null,
	};
	// CWMP_WANS: comma-separated <wan_index>.<entry_index>:<service>:<R|B>:<vid>:<ifidx>,
	// as the stock firmware numbers them; the TR069 one is the management connection
	for (let w in split(env('CWMP_WANS', ''), ',')) {
		let f = split(trim(w), ':');
		if (length(f) < 5) continue;
		let ix = split(f[0], '.');
		let o = { wan_index: +ix[0], entry_index: +(ix[1] ?? '1'), service: f[1], mode: f[2] == 'B' ? 'Bridge' : 'Route',
			link: 'linkIP', addressing: '0', vid: +f[3], ifidx: +f[4] };
		o.name = sprintf('%d_%s_%s_VID_%d', o.ifidx, o.service, f[2], o.vid);
		push(cfg.wans, o);
		if (o.service == 'TR069') cfg.mgmt = o;
	}
	let missing = filter(['url', 'username', 'password', 'connreq_user', 'manufacturer', 'oui', 'product_class', 'serial', 'sw'], (k) => cfg[k] == '');
	cfg.ok = !length(missing) && cfg.mgmt != null;
	cfg.error = length(missing) ? 'missing env: ' + join(', ', map(missing, (k) => k)) : (cfg.mgmt ? null : 'CWMP_WANS has no TR069 connection');
	cfg.summary = { ok: cfg.ok, error: cfg.error, acs: { url: cfg.url, username: cfg.username },
		connreq: { username: cfg.connreq_user, port: cfg.connreq_port, path: cfg.connreq_path },
		id: { manufacturer: cfg.manufacturer, oui: cfg.oui, product_class: cfg.product_class, serial: cfg.serial,
			hardware_version: cfg.hw, software_version: cfg.sw },
		periodic: { enable: cfg.periodic_enable, interval: cfg.interval },
		mgmt: cfg.mgmt ? { vid: cfg.mgmt.vid, name: cfg.mgmt.name } : null };
	if (getenv('CWMP_URL')) { cfg.url = getenv('CWMP_URL'); cfg.enabled = true; cfg.mock = true; }
}

// RouterOS-written runtime state: key=value lines, plus host=<mac> <ip> <name> lines
function share() {
	if (cache.share) return cache.share;
	let st = { hosts: [] };
	for (let l in split(fs.readfile(cfg.state_file) ?? '', '\n')) {
		let m = match(trim(l), /^([a-z_]+)=(.*)$/);
		if (!m) continue;
		if (m[1] == 'host') {
			let f = split(m[2], ' ');
			push(st.hosts, { mac: uc(f[0] ?? ''), ip: f[1] ?? '', name: f[2] ?? '' });
		} else st[m[1]] = m[2];
	}
	cache.share = st;
	return st;
}

// the stick's telemetry JSON, once per session
function stick() {
	if (cache.stick) return cache.stick;
	let p = fs.popen(sprintf("curl -s -m 8 '%s'", cfg.stick_url));
	let body = p.read('all');
	p.close();
	let j = null;
	try { j = json(body); } catch (e) { j = null; }
	cache.stick = j ?? {};
	return cache.stick;
}

function log_rpc(dir, body) {
	let st = fs.stat(LOG);
	if (st && st.size > LOG_MAX)
		fs.rename(LOG, LOG + '.1');
	// redact the value that follows any password/key-like parameter name
	body = replace(body ?? '', /(<Name>[^<]*(Password|Passwd|Key|Secret|PSK|Passphrase)[^<]*<\/Name>[[:space:]]*<Value[^>]*>)[^<]*/gi, '$1***');
	let f = fs.open(LOG, 'a');
	f.write(sprintf('--- %s %s\n%s\n', time_iso(), dir, body));
	f.close();
}

function xml_esc(s) {
	s = '' + (s ?? '');
	s = replace(s, /&/g, '&amp;');
	s = replace(s, /</g, '&lt;');
	s = replace(s, />/g, '&gt;');
	return replace(s, /"/g, '&quot;');
}

function xml_unesc(s) {
	s = replace(s ?? '', /&lt;/g, '<');
	s = replace(s, /&gt;/g, '>');
	s = replace(s, /&quot;/g, '"');
	s = replace(s, /&apos;/g, "'");
	return replace(s, /&amp;/g, '&');
}

// ---------------------------------------------------------------- data sources



function iface_ip(name) {
	let st = share();
	return (name == cfg.iface ? st.mgmt_ip : name == 'wan' ? st.wan_ip : null) ?? '';
}

function iface_up(name) {
	return iface_ip(name) != '';
}

function uptime() {
	// the ONT's uptime: the stick's
	return int(stick().uptime ?? 0);
}

function pon_up() {
	return stick().pon_state == 'O5';
}



function optics(k) {
	let o = stick();
	if (!pon_up()) return '';
	let f = (v, fmt, mul) => (v == null) ? '' : sprintf(fmt, v * mul);
	switch (k) {
	case 'rx': return f(o.rx_power_dbm, '%.1f', 1);
	case 'tx': return f(o.tx_power_dbm, '%.1f', 1);
	case 'temp': return o.temperature_c == null ? '' : sprintf('%d', round(o.temperature_c));
	case 'volt': return f(o.voltage_v, '%.1f', 1000);    // mV, stock %0.1f
	case 'bias': return f(o.bias_current_ma, '%.3f', 1);  // mA
	}
}

function pon_status() {
	let st = stick().pon_state;
	if (st == 'O5') return 'Up';
	if (st == null || st == 'O1') return 'NoSignal';
	return 'Initializing';
}

function hosts() {
	if (cache.hosts) return cache.hosts;
	let out = [];
	for (let h in share().hosts)
		push(out, { ip: h.ip, mac: h.mac, name: h.name, type: 'Ethernet', src: 'DHCP', active: true });
	cache.hosts = out;
	return out;
}

function cpu_usage() {
	let rd = () => map(slice(split(trim(split(fs.readfile('/proc/stat'), '\n')[0]), /[[:space:]]+/), 1), (x) => +x);
	let a = rd();
	system('sleep 1');
	let b = rd();
	let tot = 0, idle = (b[3] - a[3]) + (b[4] - a[4]);
	for (let i = 0; i < length(a); i++) tot += b[i] - a[i];
	return tot > 0 ? '' + round(100.0 * (tot - idle) / tot) : '0';
}

function wan_bytes(k) {
	// unsignedInt counter: wraps at 2^32 like the stock CPE
	return '' + (int(share()['wan_' + k] ?? '0') % 4294967296);
}

function connreq_url() {
	let ip = iface_ip(cfg.iface);
	return ip ? sprintf('http://%s:%s%s', ip, cfg.connreq_port, cfg.connreq_path) : '';
}

// ---------------------------------------------------------------- data model

const IGD = 'InternetGatewayDevice.';
const MS = IGD + 'ManagementServer.';
const PON = IGD + 'WANDevice.1.X_SKYW_WANPONInterfaceConfig.';
const WCD = IGD + 'WANDevice.1.WANConnectionDevice.';

// [ name, xsd type, writable, getter ]
function model() {
	let m = [
		[IGD + 'DeviceSummary', 'string', false, () => 'InternetGatewayDevice:1.0[](Baseline:1, IPPing:1)'],
		[IGD + 'DeviceInfo.Manufacturer', 'string', false, () => cfg.manufacturer],
		[IGD + 'DeviceInfo.ManufacturerOUI', 'string', false, () => cfg.oui],
		[IGD + 'DeviceInfo.ModelName', 'string', false, () => cfg.model],
		[IGD + 'DeviceInfo.Description', 'string', false, () => cfg.description],
		[IGD + 'DeviceInfo.ProductClass', 'string', false, () => cfg.product_class],
		[IGD + 'DeviceInfo.SerialNumber', 'string', false, () => cfg.serial],
		[IGD + 'DeviceInfo.X_SKYW_GPONSN', 'string', false, () => cfg.serial],
		[IGD + 'DeviceInfo.HardwareVersion', 'string', false, () => cfg.hw],
		[IGD + 'DeviceInfo.SoftwareVersion', 'string', false, () => cfg.sw],
		[IGD + 'DeviceInfo.SpecVersion', 'string', false, () => '1.0'],
		[IGD + 'DeviceInfo.ProvisioningCode', 'string', false, () => ''],
		[IGD + 'DeviceInfo.UpTime', 'unsignedInt', false, () => '' + uptime()],
		[IGD + 'DeviceInfo.ProcessStatus.CPUUsage', 'unsignedInt', false, cpu_usage],
		[MS + 'URL', 'string', false, () => cfg.url],
		[MS + 'Username', 'string', false, () => cfg.username],
		[MS + 'Password', 'string', false, () => ''],
		[MS + 'PeriodicInformEnable', 'boolean', false, () => cfg.periodic_enable ? '1' : '0'],
		[MS + 'PeriodicInformInterval', 'unsignedInt', false, () => '' + cfg.interval],
		[MS + 'PeriodicInformTime', 'dateTime', false, () => '0001-01-01T00:00:00Z'],
		[MS + 'ParameterKey', 'string', false, () => ''],
		[MS + 'ConnectionRequestURL', 'string', false, connreq_url],
		[MS + 'ConnectionRequestUsername', 'string', false, () => cfg.connreq_user],
		[MS + 'ConnectionRequestPassword', 'string', false, () => ''],
		[MS + 'UpgradesManaged', 'boolean', false, () => '0'],
		[PON + 'Status', 'string', false, pon_status],
		[PON + 'TXPower', 'int', false, () => optics('tx')],
		[PON + 'RXPower', 'int', false, () => optics('rx')],
		[PON + 'TransceiverTemperature', 'int', false, () => optics('temp')],
		[PON + 'SupplyVottage', 'int', false, () => optics('volt')],
		[PON + 'BiasCurrent', 'int', false, () => optics('bias')],
		[IGD + 'WANDevice.1.WANCommonInterfaceConfig.WANAccessType', 'string', false, () => 'GPON'],
		[IGD + 'WANDevice.1.WANCommonInterfaceConfig.TotalBytesReceived', 'unsignedInt', false, () => wan_bytes('rx')],
		[IGD + 'WANDevice.1.WANCommonInterfaceConfig.TotalBytesSent', 'unsignedInt', false, () => wan_bytes('tx')],
	];
	// WAN connections as the stock firmware numbers them (tr69_wanidx /
	// tr69_entryidx); TR069 maps to the tr069 interface, routed INTERNET to wan
	let ndev = {};
	for (let w in cfg.wans) {
		if (w.link != 'linkIP') continue;     // PPP connections are not modelled
		ndev[w.wan_index] = true;
		let p = sprintf('%s%d.WANIPConnection.%d.', WCD, w.wan_index, w.entry_index);
		let ifn = w.service == 'TR069' ? cfg.iface : (w.service == 'INTERNET' && w.mode == 'Route') ? 'wan' : null;
		push(m, [p + 'Enable', 'boolean', false, () => '1']);
		push(m, [p + 'Name', 'string', false, () => w.name]);
		push(m, [p + 'ConnectionStatus', 'string', false, () => (ifn && iface_up(ifn)) ? 'Connected' : 'Disconnected']);
		push(m, [p + 'ConnectionType', 'string', false, () => w.mode == 'Route' ? 'IP_Routed' : 'IP_Bridged']);
		push(m, [p + 'AddressingType', 'string', false, () => w.addressing == '1' ? 'Static' : 'DHCP']);
		push(m, [p + 'ExternalIPAddress', 'string', false, () => ifn ? iface_ip(ifn) : '']);
		push(m, [p + 'X_SKYW_ServiceList', 'string', false, () => w.service]);
	}
	push(m, [IGD + 'WANDevice.1.WANConnectionNumberOfEntries', 'unsignedInt', false, () => '' + length(keys(ndev))]);
	let h = hosts();
	push(m, [IGD + 'LANDevice.1.Hosts.HostNumberOfEntries', 'unsignedInt', false, () => '' + length(h)]);
	for (let i = 0; i < length(h); i++) {
		let p = sprintf('%sLANDevice.1.Hosts.Host.%d.', IGD, i + 1), e = h[i];
		push(m, [p + 'IPAddress', 'string', false, () => e.ip]);
		push(m, [p + 'MACAddress', 'string', false, () => e.mac]);
		push(m, [p + 'HostName', 'string', false, () => e.name]);
		push(m, [p + 'AddressSource', 'string', false, () => e.src]);
		push(m, [p + 'InterfaceType', 'string', false, () => e.type]);
		push(m, [p + 'Active', 'boolean', false, () => e.active ? '1' : '0']);
	}
	return m;
}

function inform_params() { return [
	IGD + 'DeviceSummary',
	IGD + 'DeviceInfo.HardwareVersion',
	IGD + 'DeviceInfo.SoftwareVersion',
	IGD + 'DeviceInfo.SpecVersion',
	IGD + 'DeviceInfo.ProvisioningCode',
	MS + 'ConnectionRequestURL',
	MS + 'ParameterKey',
	sprintf('%s%d.WANIPConnection.%d.ExternalIPAddress', WCD, cfg.mgmt?.wan_index ?? 1, cfg.mgmt?.entry_index ?? 1),
	// extra: push live optics with every Inform so the ACS has them cached
	PON + 'RXPower',
	PON + 'TXPower',
	PON + 'TransceiverTemperature',
]; }

// ---------------------------------------------------------------- SOAP

const ENV_OPEN = '<?xml version="1.0" encoding="UTF-8"?>\n<soap-env:Envelope xmlns:soap-env="http://schemas.xmlsoap.org/soap/envelope/" xmlns:soap-enc="http://schemas.xmlsoap.org/soap/encoding/" xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:cwmp="urn:dslforum-org:cwmp-1-0">';

function envelope(id, body) {
	return sprintf('%s<soap-env:Header><cwmp:ID soap-env:mustUnderstand="1">%s</cwmp:ID></soap-env:Header><soap-env:Body>%s</soap-env:Body></soap-env:Envelope>',
		ENV_OPEN, xml_esc(id), body);
}

function pvs(list) {
	let s = '';
	for (let p in list)
		s += sprintf('<ParameterValueStruct><Name>%s</Name><Value xsi:type="xsd:%s">%s</Value></ParameterValueStruct>',
			xml_esc(p[0]), p[1], xml_esc(p[3]()));
	return sprintf('<ParameterList soap-enc:arrayType="cwmp:ParameterValueStruct[%d]">%s</ParameterList>', length(list), s);
}

function fault(id, code, msg, extra) {
	return envelope(id, sprintf('<soap-env:Fault><faultcode>Client</faultcode><faultstring>CWMP fault</faultstring><detail><cwmp:Fault><FaultCode>%d</FaultCode><FaultString>%s</FaultString>%s</cwmp:Fault></detail></soap-env:Fault>',
		code, xml_esc(msg), extra ?? ''));
}

function inform(events) {
	let m = model(), byname = {};
	for (let p in m) byname[p[0]] = p;
	let list = [];
	for (let n in inform_params()) if (byname[n]) push(list, byname[n]);
	let ev = '';
	for (let e in events)
		ev += sprintf('<EventStruct><EventCode>%s</EventCode><CommandKey></CommandKey></EventStruct>', e);
	return envelope('' + time(), sprintf('<cwmp:Inform><DeviceId><Manufacturer>%s</Manufacturer><OUI>%s</OUI><ProductClass>%s</ProductClass><SerialNumber>%s</SerialNumber></DeviceId><Event soap-enc:arrayType="cwmp:EventStruct[%d]">%s</Event><MaxEnvelopes>1</MaxEnvelopes><CurrentTime>%s</CurrentTime><RetryCount>%d</RetryCount>%s</cwmp:Inform>',
		xml_esc(cfg.manufacturer), xml_esc(cfg.oui), xml_esc(cfg.product_class), xml_esc(cfg.serial),
		length(events), ev, time_iso(), state.retry ?? 0, pvs(list)));
}

// names matching a full name or a partial path ("X." -> all below; "" -> all)
function select(m, name) {
	if (name == '') return m;
	let out = [];
	if (substr(name, -1) == '.') {
		for (let p in m) if (index(p[0], name) == 0) push(out, p);
	} else {
		for (let p in m) if (p[0] == name) push(out, p);
	}
	return out;
}

function rpc_get_values(id, body) {
	let m = model(), list = [];
	for (let s in match(body, /<string>([^<]*)<\/string>/g) ?? []) {
		let sel = select(m, xml_unesc(s[1]));
		if (!length(sel)) return fault(id, 9005, 'Invalid parameter name: ' + s[1]);
		for (let p in sel) push(list, p);
	}
	return envelope(id, sprintf('<cwmp:GetParameterValuesResponse>%s</cwmp:GetParameterValuesResponse>', pvs(list)));
}

function rpc_get_names(id, body) {
	let path = xml_unesc(match(body, /<ParameterPath>([^<]*)<\/ParameterPath>/)?.[1] ?? '');
	let next = match(body, /<NextLevel>[[:space:]]*(1|true)[[:space:]]*<\/NextLevel>/) ? true : false;
	let m = model(), out = {}, order = [];
	let add = (n, w) => { if (!exists(out, n)) { out[n] = w; push(order, n); } };
	if (path != '' && substr(path, -1) != '.') {
		let sel = select(m, path);
		if (!length(sel)) return fault(id, 9005, 'Invalid parameter name');
		add(path, sel[0][2]);
	} else {
		let base = path == '' ? '' : path;
		let any = false;
		for (let p in m) {
			if (index(p[0], base) != 0) continue;
			any = true;
			let rest = substr(p[0], length(base));
			let parts = split(rest, '.');
			if (next) {
				if (length(parts) == 1) add(p[0], p[2]);
				else add(base + parts[0] + '.', false);
			} else {
				// every intermediate object plus the leaf
				let acc = base;
				for (let i = 0; i < length(parts) - 1; i++) { acc += parts[i] + '.'; add(acc, false); }
				add(p[0], p[2]);
			}
		}
		if (!any) return fault(id, 9005, 'Invalid parameter name');
		// a partial path with NextLevel false includes the path object itself
		if (path != '' && !next && !exists(out, path)) { out[path] = false; unshift(order, path); }
	}
	let s = '';
	for (let n in order)
		s += sprintf('<ParameterInfoStruct><Name>%s</Name><Writable>%d</Writable></ParameterInfoStruct>', xml_esc(n), out[n] ? 1 : 0);
	return envelope(id, sprintf('<cwmp:GetParameterNamesResponse><ParameterList soap-enc:arrayType="cwmp:ParameterInfoStruct[%d]">%s</ParameterList></cwmp:GetParameterNamesResponse>', length(order), s));
}

function rpc_get_attrs(id, body) {
	let m = model(), list = [];
	for (let s in match(body, /<string>([^<]*)<\/string>/g) ?? []) {
		let sel = select(m, xml_unesc(s[1]));
		if (!length(sel)) return fault(id, 9005, 'Invalid parameter name: ' + s[1]);
		for (let p in sel) push(list, p);
	}
	let s = '';
	for (let p in list)
		s += sprintf('<ParameterAttributeStruct><Name>%s</Name><Notification>0</Notification><AccessList soap-enc:arrayType="xsd:string[0]"></AccessList></ParameterAttributeStruct>', xml_esc(p[0]));
	return envelope(id, sprintf('<cwmp:GetParameterAttributesResponse><ParameterList soap-enc:arrayType="cwmp:ParameterAttributeStruct[%d]">%s</ParameterList></cwmp:GetParameterAttributesResponse>', length(list), s));
}

// ISP-initiated configuration changes are always refused: every parameter is
// read-only (9008), unknown names get 9005.
function rpc_set_values(id, body) {
	let m = model(), faults = '';
	for (let chunk in split(body, /ParameterValueStruct>/)) {
		let n = match(chunk, /<Name>([^<]*)<\/Name>/);
		if (!n) continue;
		let name = xml_unesc(n[1]);
		let sel = select(m, name);
		let known = length(sel) == 1 && sel[0][0] == name;
		faults += sprintf('<SetParameterValuesFault><ParameterName>%s</ParameterName><FaultCode>%d</FaultCode><FaultString>%s</FaultString></SetParameterValuesFault>',
			xml_esc(name), known ? 9008 : 9005, known ? 'Attempt to set a non-writable parameter' : 'Invalid parameter name');
	}
	syslog('refused SetParameterValues');
	return fault(id, 9003, 'Invalid arguments', faults);
}

const METHODS = ['GetRPCMethods', 'GetParameterNames', 'GetParameterValues', 'SetParameterValues',
	'GetParameterAttributes', 'SetParameterAttributes'];

function handle(body) {
	let id = xml_unesc(match(body, /<([A-Za-z0-9_-]+:)?ID[^>]*>([^<]*)</)?.[2] ?? '');
	let meth = match(body, /<([A-Za-z0-9_-]+:)?Body[^>]*>[[:space:]]*<([A-Za-z0-9_-]+:)?([A-Za-z]+)/)?.[3];
	syslog(sprintf('ACS -> %s', meth ?? '?'));
	switch (meth) {
	case 'GetRPCMethods': {
		let s = '';
		for (let x in METHODS) s += sprintf('<string>%s</string>', x);
		return envelope(id, sprintf('<cwmp:GetRPCMethodsResponse><MethodList soap-enc:arrayType="xsd:string[%d]">%s</MethodList></cwmp:GetRPCMethodsResponse>', length(METHODS), s));
	}
	case 'GetParameterValues': return rpc_get_values(id, body);
	case 'GetParameterNames': return rpc_get_names(id, body);
	case 'GetParameterAttributes': return rpc_get_attrs(id, body);
	case 'SetParameterAttributes':
		// accepted as a no-op: notifications are not implemented
		return envelope(id, '<cwmp:SetParameterAttributesResponse/>');
	case 'SetParameterValues': return rpc_set_values(id, body);
	case 'Download': case 'ScheduleDownload': case 'Upload': case 'Reboot': case 'FactoryReset':
	case 'AddObject': case 'DeleteObject': case 'ScheduleInform': case 'ChangeDUState': case 'CancelTransfer':
	case 'SetVouchers': case 'GetOptions': case 'GetQueuedTransfers': case 'GetAllQueuedTransfers':
		syslog(sprintf('refused %s', meth));
		return fault(id, 9001, 'Request denied');
	default:
		return fault(id, 9000, 'Method not supported');
	}
}

// ---------------------------------------------------------------- HTTP

// A records for host from the VLAN 100 DNS servers (DHCP-provided; peerdns
// is off, so they sit under "inactive"), queried from the tr069 address so
// the source rule routes the query out VLAN 100.
function resolve_mgmt(host) {
	// A records from the TR-069 VLAN's DNS servers (from the RouterOS lease);
	// RouterOS routes the query out VLAN 100
	let socket = require('socket');
	let servers = filter(split(share().dns ?? '', ','), (x) => x != '');
	let q = chr(math.rand() % 256, math.rand() % 256, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0);
	for (let l in split(host, '.')) q += chr(length(l)) + l;
	q += chr(0, 0, 1, 0, 1);
	for (let srv in servers) {
		let s = socket.create(socket.AF_INET, socket.SOCK_DGRAM);
		if (!s) continue;
		s.setopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, { tv_sec: 3, tv_usec: 0 });
		let r = (s.connect({ address: srv, port: 53 }) && s.send(q)) ? s.recv(1500) : null;
		s.close();
		if (!r || length(r) < 12 || substr(r, 0, 2) != substr(q, 0, 2)) continue;
		let an = ord(r, 6) * 256 + ord(r, 7);
		let i = length(q);
		for (let k = 0; k < an && i + 10 < length(r); k++) {
			if ((ord(r, i) & 0xc0) == 0xc0) i += 2;
			else { while (i < length(r) && ord(r, i) != 0) i += ord(r, i) + 1; i++; }
			let type = ord(r, i) * 256 + ord(r, i + 1);
			let rdlen = ord(r, i + 8) * 256 + ord(r, i + 9);
			i += 10;
			if (type == 1 && rdlen == 4)
				return sprintf('%d.%d.%d.%d', ord(r, i), ord(r, i + 1), ord(r, i + 2), ord(r, i + 3));
			i += rdlen;
		}
	}
	return null;
}

function curl_quote(s) {
	return replace(replace(s ?? '', /\\/g, '\\\\'), /"/g, '\\"');
}

function post(body) {
	let req = RUN + '/req.xml', resp = RUN + '/resp.xml', codef = RUN + '/code';
	fs.writefile(req, body ?? '');
	fs.unlink(resp);
	let route = '';
	if (!cfg.mock) {
		let hp = match(cfg.url, /^https?:\/\/([^\/:]+)(:([0-9]+))?/);
		let port = hp[3] ?? (substr(cfg.url, 0, 5) == 'https' ? '443' : '80');
		route = sprintf("--resolve '%s:%s:%s'", hp[1], port, cfg.acs_ip);
	}
	let cmd = sprintf("curl -sS -m 60 --digest -K - %s -b %s/cookies -c %s/cookies -H 'Content-Type: text/xml; charset=\"utf-8\"' -H 'SOAPAction:' -H 'Expect:' --data-binary @%s -o %s -w '%%{http_code}' '%s' >%s 2>%s/curl.err",
		route, RUN, RUN, req, resp, cfg.url, codef, RUN);
	// credential goes in on stdin as a curl config line, never to disk or argv
	let p = fs.popen(cmd, 'w');
	p.write(sprintf('user = "%s:%s"\n', curl_quote(cfg.username), curl_quote(cfg.password)));
	p.close();
	return { code: int(trim(fs.readfile(codef) ?? '0')), body: fs.readfile(resp) ?? '' };
}

function session(events) {
	cache = {};
	fs.unlink(RUN + '/cookies');
	let msg = inform(events);
	log_rpc('CPE Inform', msg);
	if (dry) { print(msg, '\n'); return true; }
	if (!cfg.mock) {
		let host = match(cfg.url, /^https?:\/\/([^\/:]+)/)?.[1];
		cfg.acs_ip = resolve_mgmt(host) ?? cfg.acs_ip;
		if (!cfg.acs_ip) { last_err = 'cannot resolve ' + host + ' via the VLAN 100 DNS'; syslog(last_err); return false; }
	}
	let r = post(msg);
	log_rpc(sprintf('ACS %d', r.code), r.body);
	if (r.code != 200 || !match(r.body, /InformResponse/)) {
		last_err = sprintf('Inform failed: HTTP %d %s', r.code, trim(fs.readfile(RUN + '/curl.err') ?? ''));
		syslog(last_err);
		return false;
	}
	let out = '';
	for (let n = 0; n < 100; n++) {
		r = post(out);
		if (r.code == 204 || (r.code == 200 && trim(r.body) == '')) break;
		log_rpc(sprintf('ACS %d', r.code), r.body);
		if (r.code != 200) { last_err = sprintf('session aborted: HTTP %d', r.code); syslog(last_err); return false; }
		cache.hosts = null;
		out = handle(r.body);
		log_rpc('CPE', out);
	}
	syslog(sprintf('session done (%s)', join(',', events)));
	return true;
}

// ---------------------------------------------------------------- main

fs.mkdir(RUN);
load_cfg();
function write_status(o) {
	fs.writefile(RUN + '/status.json', sprintf('%J', o));
	fs.writefile(RUN + '/config.json', sprintf('%J', { ...cfg.summary, acs_ip: cfg.acs_ip }));
}
if (!cfg.enabled && !dry) { syslog('disabled (CWMP_ENABLED)'); while (true) system('sleep 3600'); }
if (!cfg.ok) {
	syslog('stock configuration unusable: ' + cfg.error);
	write_status({ time: time(), ok: false, events: [], error: cfg.error, next: null, retry: 0 });
	exit(1);
}

let boot = !fs.access(RUN + '/booted');
let retry = 0;
let periodic = false;
while (true) {
	let ev = [];
	if (boot) push(ev, '1 BOOT');
	if (!boot && periodic) push(ev, '2 PERIODIC');
	if (fs.access(RUN + '/connreq')) { push(ev, '6 CONNECTION REQUEST'); fs.unlink(RUN + '/connreq'); }
	if (!length(ev)) push(ev, '2 PERIODIC');
	state.retry = retry;
	last_err = null;
	cache = {};
	let ok = false;
	if (!cfg.mock && !pon_up()) {
		// the stick doesn't hold the fibre (or can't be read): another box may be
		// the ONT and reporting as this device, so stay quiet
		last_err = sprintf('stick PON state %s, not O5: not reporting', stick().pon_state ?? 'unreadable');
		syslog(last_err);
	} else if (!cfg.mock && !iface_up(cfg.iface)) {
		last_err = 'no TR-069 VLAN lease in ' + cfg.state_file;
		syslog(last_err);
	} else
		ok = session(ev);
	if (once || dry) exit(ok ? 0 : 1);
	let wait;
	if (ok) {
		if (boot) { fs.writefile(RUN + '/booted', ''); boot = false; }
		retry = 0;
		wait = cfg.periodic_enable ? cfg.interval : 86400;
	} else {
		retry++;
		wait = min(5 * math.pow(2, min(retry, 9)), cfg.interval);
		if (match(last_err ?? '', /not O5|no TR-069 VLAN lease/)) wait = 60;
	}
	write_status({ time: time(), ok, events: ev, error: last_err, next: time() + wait, retry });
	// wake early on a connection request (cwmpd-connreq touches the file)
	periodic = true;
	for (let t = 0; t < wait; t += 5) {
		if (fs.access(RUN + '/connreq')) { periodic = false; break; }
		system('sleep 5');
	}
}

#!/usr/bin/ucode
// cwmpd-connreq (RouterOS container variant): settings from env
// (CWMP_CONNREQ_*); RouterOS forwards VLAN 100 tcp/<port> here, so there is no
// local-address check. Original header:
// cwmpd-connreq: TR-069 connection-request listener for cwmpd.
//
// Port, path, username and password come from the stock romfile
// (cwmp/stock.uc). Answers only on the tr069 (VLAN 100) address, checks HTTP
// Digest auth, then touches /tmp/cwmp/connreq so cwmpd opens a
// "6 CONNECTION REQUEST" session within a few seconds.

'use strict';

let fs = require('fs');
let socket = require('socket');
let digest = require('digest');

const RUN = '/tmp/cwmp';
const REALM = 'IGD';

function env(k, d) { let v = getenv(k); return (v == null || v == '') ? d : v; }
let port = +env('CWMP_CONNREQ_PORT', '7547');
let path = env('CWMP_CONNREQ_PATH', '/tr69');
let user = env('CWMP_CONNREQ_USERNAME', '');
let pass = env('CWMP_CONNREQ_PASSWORD', '');
let nonces = {};

function syslog(msg) { warn('cwmpd-connreq: ', msg, '\n'); }


function new_nonce() {
	let n = digest.md5(sprintf('%s%d%s', fs.readfile('/dev/urandom', 16) ?? '', time(), user));
	let now = time();
	for (let k, t in nonces) if (now - t > 120) delete nonces[k];
	nonces[n] = now;
	return n;
}

function reply(sock, status, extra) {
	sock.send(sprintf('HTTP/1.1 %s\r\n%sContent-Length: 0\r\nConnection: close\r\n\r\n', status, extra ?? ''));
}

function challenge(sock) {
	reply(sock, '401 Unauthorized', sprintf('WWW-Authenticate: Digest realm="%s", nonce="%s", qop="auth", algorithm=MD5\r\n', REALM, new_nonce()));
}

function parse_auth(h) {
	let a = {};
	for (let m in match(h, /([a-zA-Z]+)=("([^"]*)"|[^,[:space:]]*)/g) ?? [])
		a[lc(m[1])] = m[3] ?? m[2];
	return a;
}

function authorized(method, hdr) {
	let m = match(hdr, /\r\n[Aa]uthorization:[[:space:]]*Digest[[:space:]]+([^\r\n]*)/);
	if (!m || pass == '') return false;
	let a = parse_auth(m[1]);
	if (a.username != user || a.realm != REALM || !exists(nonces, a.nonce)) return false;
	let ha1 = digest.md5(sprintf('%s:%s:%s', user, REALM, pass));
	let ha2 = digest.md5(sprintf('%s:%s', method, a.uri));
	let want = a.qop
		? digest.md5(sprintf('%s:%s:%s:%s:%s:%s', ha1, a.nonce, a.nc, a.cnonce, a.qop, ha2))
		: digest.md5(sprintf('%s:%s:%s', ha1, a.nonce, ha2));
	return want == a.response;
}

fs.mkdir(RUN);
if (user == '' || pass == '') { syslog('no connection-request credentials (CWMP_CONNREQ_USERNAME/PASSWORD)'); exit(1); }
let srv = socket.listen('0.0.0.0', port, null, 8, true);   // reuseaddr: rebind through TIME_WAIT
if (!srv) { syslog('listen failed: ' + socket.error()); exit(1); }
syslog(sprintf('listening on :%d%s', port, path));

while (true) {
	let s = srv.accept();
	if (!s) continue;
	s.setopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, { tv_sec: 5, tv_usec: 0 });
	let req = '';
	while (length(req) < 8192 && index(req, '\r\n\r\n') < 0) {
		let chunk = s.recv(2048);
		if (chunk == null || chunk == '') break;
		req += chunk;
	}
	let local = s.sockname()?.address;
	let peer = s.peername()?.address;
	let rl = match(req, /^([A-Z]+) ([^ ]+) HTTP\/1\.[01]\r\n/);
	let result;
	if (!rl || (rl[1] != 'GET' && rl[1] != 'POST') || split(rl[2], '?')[0] != path) {
		reply(s, '404 Not Found');
		result = 'not found';
	} else if (!authorized(rl[1], req)) {
		challenge(s);
		result = match(req, /\r\n[Aa]uthorization:/) ? 'auth failed' : 'challenged';
	} else {
		reply(s, '200 OK');
		fs.writefile(RUN + '/connreq', '');
		syslog(sprintf('connection request from %s', peer));
		result = 'accepted';
	}
	// last outcome per kind, for the LuCI page (a bare challenge is the normal first leg)
	if (result != 'challenged') {
		let st = json(fs.readfile(RUN + '/connreq.json') ?? '{}') ?? {};
		st[result == 'accepted' ? 'last_ok' : 'last_reject'] = { time: time(), peer, result };
		fs.writefile(RUN + '/connreq.json', sprintf('%J', st));
	}
	s.close();
}

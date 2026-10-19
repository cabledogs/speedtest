#!/usr/bin/env node
'use strict';
// SEI TR-143 test server: the far end for CPE speed tests (and later latency tests) run by the ACS.
// No dependencies - plain Node.js 18+.
//
//   Download:  GET  http://<server>/download/10GB.bin   (any size: 500MB, 2GB, 10GB, or a byte count)
//   Upload:    POST or PUT http://<server>/upload       (any length; read completely, then answered)
//   Health:    GET  http://<server>/health
//   Latency:   UDP Echo Plus (TR-143 UDPEchoDiagnostics) on UDP_PORT; plain UDP echo for short packets
//
// Unlike a plain static web server, an upload is answered only after every byte has been received,
// so a CPE can't "finish" an upload test after sending just the request headers.
//
// Settings (environment, normally /etc/sei-speedtest.env):
//   HTTP_PORT (80), UDP_PORT (8007, 0 = off), BIND (:: = all IPv4 + IPv6), LOG (1 = one line per test),
//   ALLOW = comma-separated CIDRs allowed to test, e.g. "203.0.113.0/24, 2001:db8::/32" (blank = anyone)
const http = require('http');
const dgram = require('dgram');
const crypto = require('crypto');

const HTTP_PORT = Number(process.env.HTTP_PORT || 80);
const UDP_PORT = Number(process.env.UDP_PORT ?? 8007);
const BIND = process.env.BIND || '::';
const LOG = process.env.LOG !== '0';

// ---- client allowlist (so an open unmetered box can't be used by strangers) ----
function parseIp(ip) {
  ip = String(ip || '').trim().replace(/^::ffff:(?=\d+\.)/i, '');
  if (/^\d+\.\d+\.\d+\.\d+$/.test(ip)) {
    const p = ip.split('.').map(Number);
    return p.some(x => x > 255) ? null : { v: 4, n: p.reduce((a, x) => (a << 8n) | BigInt(x), 0n) };
  }
  if (!ip.includes(':')) return null;
  let [head, tail] = ip.split('::');
  const h = head ? head.split(':') : [], t = tail !== undefined && tail ? tail.split(':') : [];
  if (tail === undefined && h.length !== 8) return null;
  const groups = [...h, ...Array(8 - h.length - t.length).fill('0'), ...t];
  if (groups.length !== 8 || groups.some(g => !/^[0-9a-f]{1,4}$/i.test(g))) return null;
  return { v: 6, n: groups.reduce((a, g) => (a << 16n) | BigInt(parseInt(g, 16)), 0n) };
}
const ALLOW = String(process.env.ALLOW || '').split(/[\s,]+/).filter(Boolean).map(c => {
  const [ip, bits] = c.split('/'); const a = parseIp(ip);
  if (!a) { console.error(`ALLOW: ignoring bad entry "${c}"`); return null; }
  const width = a.v === 4 ? 32 : 128; const b = bits === undefined ? width : Number(bits);
  const mask = b === 0 ? 0n : ((1n << BigInt(width)) - 1n) ^ ((1n << BigInt(width - b)) - 1n);
  return { v: a.v, mask, net: a.n & mask };
}).filter(Boolean);
const allowed = ip => {
  if (!ALLOW.length) return true;
  const a = parseIp(ip); if (!a) return false;
  return ALLOW.some(r => r.v === a.v && (a.n & r.mask) === r.net);
};
const MAX_DOWNLOAD = 100 * 1024 ** 3; // 100 GB cap per request

// 4 MB of random data, sent over and over: random so nothing on the path can compress it
const CHUNK = crypto.randomBytes(4 * 1024 * 1024);
const log = (...a) => LOG && console.log(new Date().toISOString(), ...a);
const peer = req => String(req.socket.remoteAddress || '').replace(/^::ffff:/, '');
const rate = (bytes, ms) => (ms > 0 ? (bytes * 8 / (ms / 1000) / 1e6).toFixed(1) : '?');

function parseSize(name) {
  const m = String(name).match(/^(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?(?:\.bin)?$/i);
  if (!m) return null;
  const mult = { B: 1, KB: 1024, MB: 1024 ** 2, GB: 1024 ** 3 }[(m[2] || 'B').toUpperCase()];
  const n = Math.round(parseFloat(m[1]) * mult);
  return n > 0 && n <= MAX_DOWNLOAD ? n : null;
}

function download(req, res, size) {
  res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': size, 'Cache-Control': 'no-store' });
  if (req.method === 'HEAD') return res.end();
  const t0 = Date.now(); let sent = 0;
  const pump = () => {
    while (sent < size) {
      const n = Math.min(CHUNK.length, size - sent);
      sent += n;
      if (!res.write(n === CHUNK.length ? CHUNK : CHUNK.subarray(0, n))) return res.once('drain', pump);
    }
    res.end();
  };
  res.on('close', () => log(`download ${peer(req)} ${sent}/${size} bytes in ${Date.now() - t0} ms = ${rate(sent, Date.now() - t0)} Mbps${sent < size ? ' (client stopped early - normal for time-based tests)' : ''}`));
  pump();
}

function upload(req, res) {
  const t0 = Date.now(); let got = 0;
  req.on('data', c => { got += c.length; });
  req.on('end', () => {
    const ms = Date.now() - t0;
    log(`upload ${peer(req)} ${got} bytes in ${ms} ms = ${rate(got, ms)} Mbps`);
    const body = `received ${got} bytes\n`;
    res.writeHead(200, { 'Content-Type': 'text/plain', 'Content-Length': Buffer.byteLength(body), Connection: 'close' });
    res.end(body);
  });
  req.on('aborted', () => log(`upload ${peer(req)} aborted after ${got} bytes in ${Date.now() - t0} ms = ${rate(got, Date.now() - t0)} Mbps (normal for time-based tests)`));
}

const server = http.createServer((req, res) => {
  const path = decodeURIComponent((req.url || '/').split('?')[0]);
  if ((req.method === 'GET' || req.method === 'HEAD') && path === '/health') { res.writeHead(200, { 'Content-Type': 'text/plain' }); return res.end('ok\n'); }
  if (!allowed(req.socket.remoteAddress)) {
    log(`refused ${req.socket.remoteAddress} ${req.method} ${path} (not in ALLOW)`);
    res.writeHead(403, { 'Content-Type': 'text/plain', Connection: 'close' }); return res.end('forbidden\n');
  }
  const dl = path.match(/^\/download\/([^/]+)$/);
  if (dl && (req.method === 'GET' || req.method === 'HEAD')) {
    const size = parseSize(dl[1]);
    if (!size) { res.writeHead(404, { 'Content-Type': 'text/plain' }); return res.end('size must look like 500MB.bin, 2GB.bin or a byte count (max 100GB)\n'); }
    return download(req, res, size);
  }
  if (/^\/upload(\/|$)/.test(path) && (req.method === 'POST' || req.method === 'PUT')) return upload(req, res);
  res.writeHead(404, { 'Content-Type': 'text/plain' });
  res.end('SEI TR-143 test server\n  GET /download/10GB.bin\n  POST|PUT /upload\n');
});
server.requestTimeout = 0; server.headersTimeout = 60000; server.keepAliveTimeout = 5000; server.timeout = 0;
// "::" (IPv4 + IPv6) falls back to IPv4 only on hosts with IPv6 disabled
let httpBind = BIND;
server.on('error', e => {
  if (e.code === 'EAFNOSUPPORT' && httpBind === '::') { console.log('IPv6 not available - listening on IPv4 only'); httpBind = '0.0.0.0'; return server.listen(HTTP_PORT, httpBind); }
  console.error('HTTP:', e.message); process.exit(1);
});
server.listen(HTTP_PORT, BIND, () => console.log(`HTTP test server on [${httpBind}]:${HTTP_PORT}  (download: /download/<size>.bin, upload: /upload)${ALLOW.length ? `, allowed: ${process.env.ALLOW}` : ', open to everyone (set ALLOW to restrict)'}`));

// UDP Echo Plus (TR-143 Appendix A): the first 20 bytes are TestGenSN, TestRespSN, TestRespRecvTimeStamp,
// TestRespReplyTimeStamp, TestRespReplyFailureCount (uint32, network order, timestamps in microseconds).
// The server fills in the last four and returns the packet. Shorter packets are echoed unchanged (RFC 862).
if (UDP_PORT) {
  const udpStart = bind => {
  const udp = dgram.createSocket(bind.includes(':') ? { type: 'udp6', ipv6Only: false } : 'udp4'); let respSN = 0;
  const usec = () => Number((process.hrtime.bigint() / 1000n) & 0xffffffffn);
  udp.on('message', (msg, rinfo) => {
    const recv = usec();
    if (!allowed(rinfo.address)) return;
    const out = Buffer.from(msg);
    if (out.length >= 20) {
      out.writeUInt32BE(respSN = (respSN + 1) >>> 0, 4);
      out.writeUInt32BE(recv, 8);
      out.writeUInt32BE(0, 16);
      out.writeUInt32BE(usec(), 12);
    }
    udp.send(out, rinfo.port, rinfo.address);
  });
  udp.on('error', e => {
    if (e.code === 'EAFNOSUPPORT' && bind === '::') { udp.close(); return udpStart('0.0.0.0'); }
    console.error('UDP echo:', e.message);
  });
  udp.bind(UDP_PORT, bind, () => console.log(`UDP Echo Plus on [${bind}]:${UDP_PORT}`));
  };
  udpStart(BIND);
}

for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => { server.close(); process.exit(0); });

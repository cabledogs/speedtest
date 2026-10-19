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
// Settings (environment): HTTP_PORT (80), UDP_PORT (8007, 0 = off), BIND (0.0.0.0), LOG (1 = one line per test)
const http = require('http');
const dgram = require('dgram');
const crypto = require('crypto');

const HTTP_PORT = Number(process.env.HTTP_PORT || 80);
const UDP_PORT = Number(process.env.UDP_PORT ?? 8007);
const BIND = process.env.BIND || '0.0.0.0';
const LOG = process.env.LOG !== '0';
const MAX_DOWNLOAD = 100 * 1024 ** 3; // 100 GB cap per request

// 4 MB of random data, sent over and over: random so nothing on the path can compress it
const CHUNK = crypto.randomBytes(4 * 1024 * 1024);
const log = (...a) => LOG && console.log(new Date().toISOString(), ...a);
const peer = req => (req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').split(',')[0].trim();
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
server.listen(HTTP_PORT, BIND, () => console.log(`HTTP test server on ${BIND}:${HTTP_PORT}  (download: /download/<size>.bin, upload: /upload)`));

// UDP Echo Plus (TR-143 Appendix A): the first 20 bytes are TestGenSN, TestRespSN, TestRespRecvTimeStamp,
// TestRespReplyTimeStamp, TestRespReplyFailureCount (uint32, network order, timestamps in microseconds).
// The server fills in the last four and returns the packet. Shorter packets are echoed unchanged (RFC 862).
if (UDP_PORT) {
  const udp = dgram.createSocket('udp4'); let respSN = 0;
  const usec = () => Number((process.hrtime.bigint() / 1000n) & 0xffffffffn);
  udp.on('message', (msg, rinfo) => {
    const recv = usec();
    const out = Buffer.from(msg);
    if (out.length >= 20) {
      out.writeUInt32BE(respSN = (respSN + 1) >>> 0, 4);
      out.writeUInt32BE(recv, 8);
      out.writeUInt32BE(0, 16);
      out.writeUInt32BE(usec(), 12);
    }
    udp.send(out, rinfo.port, rinfo.address);
  });
  udp.on('error', e => console.error('UDP echo:', e.message));
  udp.bind(UDP_PORT, BIND, () => console.log(`UDP Echo Plus on ${BIND}:${UDP_PORT}`));
}

for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => { server.close(); process.exit(0); });

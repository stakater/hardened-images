// The functional test's HTTP server (functional/test.bats), run by the image
// under test from a ConfigMap. Each answer uses a part of Node a real
// application relies on: OpenSSL (a SHA-256 digest), zlib (a gzip round
// trip), full ICU (a German month name) and Temporal (date arithmetic).
'use strict';
const http = require('node:http');
const crypto = require('node:crypto');
const zlib = require('node:zlib');

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const send = (status, body) => {
    res.writeHead(status, { 'content-type': 'application/json' });
    res.end(JSON.stringify(body) + '\n');
  };
  if (url.pathname === '/healthz') {
    send(200, { ok: true });
  } else if (url.pathname === '/hello' && req.method === 'GET') {
    const name = url.searchParams.get('name') || 'world';
    send(200, {
      greeting: `hello ${name}`,
      node: process.version,
      openssl: process.versions.openssl,
      sha256: crypto.createHash('sha256').update(name).digest('hex'),
      gzip: zlib.gunzipSync(zlib.gzipSync(name.repeat(100))).toString() === name.repeat(100),
      month: new Intl.DateTimeFormat('de', { month: 'long' }).format(new Date(2020, 0, 15)),
      nextWeek: Temporal.PlainDate.from('2026-12-25').add({ days: 7 }).toString(),
    });
  } else if (url.pathname === '/echo' && req.method === 'POST') {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => send(200, { received: Buffer.concat(chunks).toString().toUpperCase() }));
  } else {
    send(404, { error: 'not found' });
  }
});
server.listen(8080);

#!/usr/bin/env node
// Stand-in for proxy/ (the jyutkeep-translate Worker) so harness runs never
// spend Google quota or need an Apple receipt. Same path and status codes.
// Special words force each failure the app must handle.
import http from 'node:http';
import fs from 'node:fs';

const PORT = Number(process.env.FAKE_PROXY_PORT ?? 3796);
const LOG = process.env.FAKE_PROXY_LOG;
const FAKE_JWS = 'harness-fake-jws'; // matches HarnessOverrides.fakeJWS

const WORDS = {
  eat: '食',
  hello: '你好',
  lion: '獅子',
  elephant: '大象',
  water: '水',
  zzunmapped: '嘢嘢嘢', // not in dict.sqlite as one entry: exercises the unmapped Pick
};

const FAILURES = {
  zzquota: [429, { error: 'quota_exceeded' }],
  zzdown: [502, { error: 'translation_unavailable' }],
  zzforbidden: [403, { error: 'not_entitled' }],
};

function send(res, status, body) {
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify(body));
}

const server = http.createServer((req, res) => {
  if (req.method !== 'POST' || req.url !== '/translate') return send(res, 400, { error: 'invalid_request' });
  let raw = '';
  req.on('data', (c) => (raw += c));
  req.on('end', () => {
    let body;
    try { body = JSON.parse(raw); } catch { return send(res, 400, { error: 'invalid_request' }); }
    const q = String(body.q ?? '').trim().toLowerCase();
    if (LOG) fs.appendFileSync(LOG, JSON.stringify({ at: new Date().toISOString(), q, jws: body.jws === FAKE_JWS }) + '\n');
    if (body.jws !== FAKE_JWS) return send(res, 401, { error: 'invalid_transaction' });
    if (q === 'zzhang') return; // never answers: the app's 4s timeout must fire
    if (FAILURES[q]) return send(res, ...FAILURES[q]);
    if (!WORDS[q]) return send(res, 502, { error: 'translation_unavailable' });
    send(res, 200, { characters: WORDS[q] });
  });
});

server.listen(PORT, '127.0.0.1', () => console.log(`fake-proxy on http://127.0.0.1:${PORT}/translate`));

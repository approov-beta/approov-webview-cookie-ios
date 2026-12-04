//
// MIT License
//
// Copyright (c) 2016-present, Approov Ltd.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
// publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
// subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
// ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
// THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

// Live test of the binding WAF rules (cloudflare/waf-binding-rule.txt, cloudflare/waf-binding-rule-header.txt) on a
// Cloudflare zone.
//
//   node waf-check.mjs keys
//       writes a throwaway ES256 key: waf-test-key.json (private, keep local) and waf-test-jwks.json (public).
//       Put waf-test-jwks.json into an API Shield token configuration that reads the cookie __Host-Approov-Token,
//       and deploy the rule with that configuration ID, your test host, "/api" as the protected path,
//       "https://app.example.com" as the preflight origin, "sess" as the session cookie (cookie rule) and
//       "authorization" as the header (header rule). Both rules can be on the same host at once.
//
//   node waf-check.mjs https://<test-host>          checks the cookie rule
//   node waf-check.mjs header https://<test-host>   checks the header rule
//       Each sends its cases and checks each verdict. The test host must route to an origin that answers 200 and
//       never 403, for example origin-worker.js in this folder on a Custom Domain. 403 means a rule blocked it, 400
//       that Cloudflare refused it before the rules.
//
// Same file in approov-webview-cookie-ios and approov-webview-cookie-android. See Testing/README.md.
import { createPrivateKey, generateKeyPairSync, sign } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { request } from 'node:https';

const headerMode = process.argv[2] === 'header';
const arg = headerMode ? process.argv[3] : process.argv[2];
const KID = 'approov-webview-waf-test';

if (arg === 'keys') {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  writeFileSync('waf-test-key.json', JSON.stringify({ kid: KID, jwk: privateKey.export({ format: 'jwk' }) }), { mode: 0o600 });
  writeFileSync('waf-test-jwks.json', JSON.stringify({ keys: [{ ...publicKey.export({ format: 'jwk' }), kid: KID, alg: 'ES256', use: 'sig' }] }));
  console.log('waf-test-key.json and waf-test-jwks.json written');
  process.exit(0);
}
if (!arg || !arg.startsWith('https://')) {
  console.error('usage: node waf-check.mjs keys | node waf-check.mjs [header] https://<test-host>');
  process.exit(2);
}

const HOST = arg.replace(/\/$/, '');
const { kid, jwk } = JSON.parse(readFileSync('waf-test-key.json', 'utf8'));
const key = createPrivateKey({ key: jwk, format: 'jwk' });
const otherKey = generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey;
const b64u = (b) => Buffer.from(b).toString('base64url');
const now = () => Math.floor(Date.now() / 1000);

function mint(claims = {}, { exp = now() + 300, signer = key, alg = 'ES256', tamper = false } = {}) {
  const head = b64u(JSON.stringify({ alg, typ: 'JWT', kid }));
  const body = b64u(JSON.stringify({ iss: 'approov-webview-waf-test', iat: now(), exp, ...claims }));
  if (alg === 'none') return `${head}.${body}.`;
  const s = b64u(sign('sha256', Buffer.from(`${head}.${body}`), { key: signer, dsaEncoding: 'ieee-p1363' }));
  return `${head}.${body}.${tamper ? (s[0] === 'A' ? 'B' : 'A') + s.slice(1) : s}`;
}

const S40 = 'sessA1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8';   // 40 characters
const S20 = 'abcdefghij0123456789';                           // 20 characters
const S21 = 'abcdefghij0123456789X';                          // 21 characters
const tail = (s, n) => s.slice(-n);
const T = (token) => `__Host-Approov-Token=${token}`;
const bound = (s, n) => `${T(mint({ bind: tail(s, n) }))}; sess=${s}`;
const ATTACKER = 'attackerSessionValue0123456789abcdef';

const BLOCK = 'block', ALLOW = 'allow';
// Many small headers: Cloudflare may then leave some out of http.request.headers and set .truncated.
const padding = (n) => Object.fromEntries(Array.from({ length: n }, (_, i) => [`x-pad-${i}`, 'p']));

const cookieCases = [
  ['no token', BLOCK, {}],
  ['valid token, no session (anonymous)', ALLOW, { cookie: T(mint()) }],
  ['valid bound token, 40-char session, 20-char bind', ALLOW, { cookie: bound(S40, 20) }],
  ['bind is not the session suffix', BLOCK, { cookie: `${T(mint({ bind: 'XXXXXXXXXXXXXXXXXXXX' }))}; sess=${S40}` }],
  ['bind of 7 characters (too short)', BLOCK, { cookie: bound(S40, 7) }],
  ['bind of 8 characters (minimum)', ALLOW, { cookie: bound(S40, 8) }],
  ['20-char session, bind of 10 (exactly half)', ALLOW, { cookie: bound(S20, 10) }],
  ['20-char session, bind of 11 (more than half)', BLOCK, { cookie: bound(S20, 11) }],
  ['21-char session, bind of 10 (odd length, within half)', ALLOW, { cookie: bound(S21, 10) }],
  ['21-char session, bind of 11 (odd length, over half)', BLOCK, { cookie: bound(S21, 11) }],
  ['token without bind claim, with a session', BLOCK, { cookie: `${T(mint())}; sess=${S40}` }],
  ['empty session cookie, unbound token (anonymous)', ALLOW, { cookie: `${T(mint())}; sess=` }],
  ['duplicated token cookie', BLOCK, { cookie: `${T(mint({ bind: tail(S40, 20) }))}; ${bound(S40, 20)}` }],
  ['duplicated session cookie, matching one first', BLOCK, { cookie: `${bound(S40, 20)}; sess=${ATTACKER}` }],
  ['duplicated session cookie, attacker one first', BLOCK, { cookie: `${T(mint({ bind: tail(S40, 20) }))}; sess=${ATTACKER}; sess=${S40}` }],
  ['expired token', BLOCK, { cookie: T(mint({}, { exp: now() - 60 })) }],
  ['tampered signature', BLOCK, { cookie: T(mint({}, { tamper: true })) }],
  ['token signed by another key', BLOCK, { cookie: T(mint({}, { signer: otherKey })) }],
  ['unsigned token (alg none)', BLOCK, { cookie: T(mint({}, { alg: 'none' })) }],
  ['token only in an Authorization header', BLOCK, { headers: { Authorization: `Bearer ${mint()}` } }],
  ['path /api exactly, no token', BLOCK, { path: '/api' }],
  ['path outside /api, no token', ALLOW, { path: '/public/page' }],
  ['path /apix (prefix lookalike), no token', ALLOW, { path: '/apix' }],
  ['permitted CORS preflight, no token', ALLOW, { method: 'OPTIONS', headers: { Origin: 'https://app.example.com', 'Access-Control-Request-Method': 'POST' } }],
  ['preflight from another origin', BLOCK, { method: 'OPTIONS', headers: { Origin: 'https://evil.example', 'Access-Control-Request-Method': 'POST' } }],
  ['preflight for a method not allowed (PATCH)', BLOCK, { method: 'OPTIONS', headers: { Origin: 'https://app.example.com', 'Access-Control-Request-Method': 'PATCH' } }],
  ['ordinary OPTIONS, no token', BLOCK, { method: 'OPTIONS' }],
  ['POST with a valid bound token', ALLOW, { method: 'POST', body: '{"a":1}', cookie: bound(S40, 20) }],
  ['path in upper case (/API/orders), no token', BLOCK, { path: '/API/orders' }],
  ['150 padding headers, token bound to another session', BLOCK, { headers: padding(150), cookie: `${T(mint({ bind: tail(ATTACKER, 20) }))}; sess=${S40}` }],
];

// Header rule. A realistic bearer value is 60 characters; the bind claim is its last 20.
const BEARER = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ2aWN0aW0ifQ.victim-signature-0123';
const OWN = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJhdHRhY2tlciJ9.attacker-signature';
const hbound = (value, n) => T(mint({ bind: tail(value, n) }));
const headerCases = [
  ['valid token, no header (anonymous)', ALLOW, { cookie: T(mint()) }],
  ['header matches the bind claim', ALLOW, { cookie: hbound(BEARER, 20), headers: { Authorization: BEARER } }],
  ['bind is not the header suffix', BLOCK, { cookie: hbound(OWN, 20), headers: { Authorization: BEARER } }],
  ['token without bind claim, with a header', BLOCK, { cookie: T(mint()), headers: { Authorization: BEARER } }],
  ['bind of 7 characters (too short)', BLOCK, { cookie: hbound(BEARER, 7), headers: { Authorization: BEARER } }],
  ['bind of 8 characters (minimum)', ALLOW, { cookie: hbound(BEARER, 8), headers: { Authorization: BEARER } }],
  ['20-char value, bind of 10 (exactly half)', ALLOW, { cookie: hbound('Bearer abcdefghijklm', 10), headers: { Authorization: 'Bearer abcdefghijklm' } }],
  ['20-char value, bind of 11 (more than half)', BLOCK, { cookie: hbound('Bearer abcdefghijklm', 11), headers: { Authorization: 'Bearer abcdefghijklm' } }],
  ['own token, then text ending with the stolen bind', BLOCK, { cookie: hbound(BEARER, 20), headers: { Authorization: `${OWN} x${tail(BEARER, 20)}` } }],
  ['own token, then a comma and the bound value', BLOCK, { cookie: hbound(BEARER, 20), headers: { Authorization: `${OWN}, ${BEARER.slice(7)}` } }],
  ['bound value without a scheme', BLOCK, { cookie: hbound(BEARER, 20), headers: { Authorization: BEARER.slice(7) } }],
  ['header sent twice, matching one first', BLOCK, { cookie: hbound(BEARER, 20), headers: { Authorization: [BEARER, OWN] } }],
  ['header sent twice, own one first', BLOCK, { cookie: hbound(BEARER, 20), headers: { Authorization: [OWN, BEARER] } }],
  ['duplicated token cookie', BLOCK, { cookie: `${T(mint())}; ${hbound(BEARER, 20)}`, headers: { Authorization: BEARER } }],
  ['150 padding headers, token bound to another value', BLOCK, { cookie: hbound(OWN, 20), headers: { ...padding(150), Authorization: BEARER } }],
  ['path in upper case (/API/orders), no token', BLOCK, { path: '/API/orders' }],
  ['no token, header only', BLOCK, { headers: { Authorization: BEARER } }],
  ['permitted CORS preflight, no token', ALLOW, { method: 'OPTIONS', headers: { Origin: 'https://app.example.com', 'Access-Control-Request-Method': 'GET', 'Access-Control-Request-Headers': 'authorization' } }],
  ['POST with a header-bound token', ALLOW, { method: 'POST', body: '{"a":1}', cookie: hbound(BEARER, 20), headers: { Authorization: BEARER } }],
];
const cases = headerMode ? headerCases : cookieCases;

// node:https, not fetch: fetch joins a repeated header into one value.
function send(method, url, headers, body) {
  return new Promise((resolve, reject) => {
    const req = request(url, { method, headers }, (res) => { res.resume(); res.on('end', () => resolve(res.statusCode)); });
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

let passed = 0;
for (const [name, want, o] of cases) {
  const headers = { ...(o.headers || {}) };
  if (o.cookie) headers.Cookie = o.cookie;
  if (o.body) headers['Content-Type'] = 'application/json';
  const status = await send(o.method || 'GET', HOST + (o.path || '/api/orders'), headers, o.body);
  // 2xx: the origin answered. 403: a rule blocked it. 400: Cloudflare refused the request before the rules ran (it
  // does that for a repeated Authorization header). Anything else is unexpected and fails the case.
  const got = status >= 200 && status < 300 ? ALLOW : status === 403 || status === 400 ? BLOCK : 'error';
  if (got === want) passed++;
  console.log(`${got === want ? 'PASS' : 'FAIL'}  ${status}  ${want.padEnd(5)}  ${name}`);
}
console.log(`\n${passed} of ${cases.length} passed`);
process.exit(passed === cases.length ? 0 : 1);

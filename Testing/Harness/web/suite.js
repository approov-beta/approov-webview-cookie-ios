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

/* Shared WebView test suite. Test-only harness channel; the library itself needs no page cooperation. */
(async () => {
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const log = (m) => { try { const el = document.getElementById('log'); if (el) el.textContent += m + '\n'; } catch (e) {} console.log('[suite] ' + m); };
  const status = (m) => { try { document.getElementById('status').textContent = m; } catch (e) {} };
  const reportNative = (payload) => {
    const json = JSON.stringify(payload);
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness) return window.webkit.messageHandlers.harness.postMessage(json);
    if (window.Harness && window.Harness.report) return window.Harness.report(json);
    log('no native harness channel; result: ' + json);
  };
  let cfg = {};
  try { cfg = window.__harnessConfig || (window.Harness && window.Harness.config ? JSON.parse(window.Harness.config()) : {}); } catch (e) { cfg = {}; }
  const q = new URLSearchParams(location.search);
  for (const [k, v] of q) if (!(k in cfg)) cfg[k] = v;
  const api = cfg.api || (location.protocol === 'https:' ? location.origin : 'https://localhost:18843');
  const api2 = cfg.api2 || 'https://localhost:18844';
  const crossSite = cfg.crossSite || 'https://127.0.0.1:18843';
  const loopSeconds = Number(cfg.loop || 45);
  const lifetime = Number(cfg.lifetime || 20);
  const universal = String(cfg.universal) === '1';      // native prepares every request (Android intercept)
  const hooked = String(cfg.hook) !== '0';             // JS fetch/XHR hook installed natively
  const sameOriginPage = location.origin === api;
  const run = Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
  const cid = (n) => run + '-' + n;
  const results = []; const obs = { href: location.href, userAgent: navigator.userAgent, config: cfg, run };
  const check = (name, actual, expected, extra) => { results.push({ name, passed: actual === expected, actual, expected, ...(extra || {}) }); log((actual === expected ? 'PASS ' : 'FAIL ') + name + (extra ? ' ' + JSON.stringify(extra) : '')); };
  const echo = async (url, opts = {}) => {
    const init = { cache: 'no-store', credentials: 'include', ...opts };
    init.headers = { 'X-Client-Time': String(Date.now()), ...(opts.headers || {}) };
    try { const r = await fetch(url, init); let body = null; try { body = await r.json(); } catch (e) {} return { status: r.status, body }; }
    catch (e) { return { status: 0, error: String(e) }; }
  };
  // Records for a case, preflights excluded unless asked for (a CORS GET with a custom header also preflights).
  const recorded = async (name, minCount = 1, waitMs = 4000, includePreflight = false) => {
    const deadline = Date.now() + waitMs; let rows = [];
    while (Date.now() < deadline) {
      try { rows = await (await fetch(api + '/requests?case=' + encodeURIComponent(cid(name)), { cache: 'no-store' })).json(); } catch (e) { rows = []; }
      if (!includePreflight) rows = rows.filter(r => r.method !== 'OPTIONS');
      if (rows.length >= minCount) break;
      await sleep(150);
    }
    return rows;
  };
  const xhr = (method, url, { withCredentials = true, body = null, async = true, headers = {} } = {}) => new Promise(resolve => {
    const x = new XMLHttpRequest();
    try {
      x.open(method, url, async); x.withCredentials = withCredentials;
      x.setRequestHeader('X-Client-Time', String(Date.now()));
      for (const [name, value] of Object.entries(headers)) x.setRequestHeader(name, value);
      x.onloadend = () => { let b = null; try { b = JSON.parse(x.responseText); } catch (e) {} resolve({ status: x.status, body: b }); };
      x.send(body);
      if (!async) { let b = null; try { b = JSON.parse(x.responseText); } catch (e) {} resolve({ status: x.status, body: b }); }
    } catch (e) { resolve({ status: 0, error: String(e) }); }
  });
  const loadImage = (url) => new Promise(resolve => { const img = new Image(); img.onload = () => resolve(true); img.onerror = () => resolve(false); img.src = url; });
  const accepted = (row) => !!row && ['ok', 'unverified'].includes(row.tokenStatus);

  try {
    status('running ' + (cfg.mode || 'suite'));
    if (cfg.mode === 'mockRejected') {
      // A device that fails attestation, then passes. The native harness rejects the first Custom JWT fetches and runs
      // the status's pageScript on each change and after each page load, as docs/how-it-works.md shows.
      const seen = [];
      window.addEventListener('approov:status', (e) => seen.push(e.detail && e.detail.status));
      const until = async (wanted, ms) => {
        const deadline = Date.now() + ms;
        while (Date.now() < deadline && !seen.includes(wanted)) {
          await echo(api + '/api/echo?case=' + cid('poll'));   // a page that keeps using its API
          await sleep(500);
        }
        return seen.includes(wanted);
      };
      const first = await echo(api + '/api/echo?case=' + cid('while-rejected'));
      check('request_while_rejected_has_no_token', first.status + ':' + ((first.body && first.body.reason) || ''), '401:token_missing');
      check('page_learns_rejected', await until('rejected', 10000), true, { seen: seen.slice() });
      check('page_learns_active_when_attestation_passes', await until('active', 40000), true, { seen: seen.slice() });
      check('global_status_is_active', window.approovStatus, 'active');
      const after = await echo(api + '/api/echo?case=' + cid('after-recovery'));
      check('request_after_recovery_accepted', after.status === 200 && accepted(after.body), true, { status: after.status, reason: after.body && after.body.reason });
      reportNative({ results, observations: obs });
      return;
    }
    if (cfg.mode === 'mockHeaderRace') {
      // Measures requests with two Authorization values in flight at once. Each scenario reports how many requests
      // failed and how many Custom JWTs the publisher fetched for it.
      const A = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJyYWNlLWEifQ.race-signature-a-' + run;
      const B = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJyYWNlLWIifQ.race-signature-b-' + run;
      // The publisher's fetch count: a reply from the iOS harness app, a call into the Android one.
      const calls = async () => {
        const handlers = window.webkit && window.webkit.messageHandlers;
        if (handlers && handlers.harnessStats) return (await handlers.harnessStats.postMessage({})).providerCalls;
        return window.Harness && window.Harness.providerCalls ? window.Harness.providerCalls() : -1;
      };
      const send = (value, url) => echo(url, { headers: { Authorization: value } }).then(r => ({ value: value === A ? 'A' : 'B', ...r }));
      const scenario = async (name, start) => {
        const before = await calls(), started = Date.now();
        const rows = await Promise.all(start());
        const failed = rows.filter(r => r.status !== 200);
        obs[name] = { total: rows.length, failed: failed.length, jwtFetches: (await calls()) - before, ms: Date.now() - started,
                      failures: failed.slice(0, 8).map(r => r.value + ' ' + r.status + ' ' + (r.body && r.body.bindingStatus)) };
        check(name + '_no_failures', failed.length, 0, obs[name]);
      };
      const many = (n, value, base, tag) => Array.from({ length: n }, (_, i) => send(value, base + '/api/header/echo?case=' + cid(tag + '-' + i)));
      await send(A, api + '/api/header/echo?case=' + cid('race-bind'));
      // 1. Rotation, as at a token refresh: ten requests with the old value in flight, then ten with the new one.
      await scenario('rotation', () => [...many(10, A, api, 'rot-a'), ...many(10, B, api, 'rot-b')]);
      // 2. Two values side by side, as with two APIs on one host that take different tokens.
      await scenario('alternation', () => Array.from({ length: 20 }, (_, i) => send(i % 2 ? A : B, api + '/api/header/echo?case=' + cid('alt-' + i))));
      // 3. Rotation across origins: every request is preflighted.
      await send(A, api2 + '/api/header/echo?case=' + cid('race-bind-2'));
      await scenario('crossOriginRotation', () => [...many(10, A, api2, 'xrot-a'), ...many(10, B, api2, 'xrot-b')]);
      // 4. Two values alternating over time, one request at a time.
      await scenario('slowAlternation', () => {
        const out = [];
        let chain = Promise.resolve();
        for (let i = 0; i < 10; i++) {
          chain = chain.then(() => sleep(50)).then(() => send(i % 2 ? A : B, api + '/api/header/echo?case=' + cid('slow-' + i)));
          out.push(chain);
        }
        return out;
      });
      reportNative({ results, observations: obs });
      return;
    }
    if (cfg.headerBinding) {
      // Header binding: the JWT is bound to the Authorization header the page sends. On Android the publisher reads it
      // from the request in shouldInterceptRequest; on iOS the publisher's page script reads it from fetch and XHR.
      // The page does nothing special. Requests under /api/header/ are checked
      // against the header by the backend, the same rule as cloudflare/waf-binding-rule-header.txt.
      const A = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJoYXJuZXNzLWEifQ.harness-signature-a-' + run;
      const B = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJoYXJuZXNzLWIifQ.harness-signature-b-' + run;
      const suffix = (value) => value.slice(-20);
      const bound = (r, value) => r.status === 200 && !!r.body && r.body.bindingStatus === 'ok' && r.body.bind === suffix(value);
      const withHeader = (value, url) => echo(url, { headers: { Authorization: value } });
      const why = (r) => ({ status: r.status, binding: r.body && r.body.bindingStatus, reason: r.body && r.body.reason });

      let r = await echo(api + '/api/echo?case=' + cid('before_header'));
      check('token_present_before_first_header_request', r.status === 200 && !!r.body && r.body.bound === false, true, why(r));
      r = await withHeader(A, api + '/api/header/echo?case=' + cid('first'));
      check('first_header_bound', bound(r, A), true, why(r));
      const first = r.body && r.body.tokenHash;
      r = await echo(api + '/api/echo?case=' + cid('without_header'));
      check('request_without_header_keeps_the_bound_token', r.status === 200 && !!r.body && r.body.bind === suffix(A), true, why(r));
      r = await withHeader(A, api + '/api/header/echo?case=' + cid('again'));
      check('same_header_reuses_the_token', bound(r, A) && r.body.tokenHash === first, true, why(r));
      r = await withHeader(B, api + '/api/header/echo?case=' + cid('rotated'));
      check('rotated_header_rebinds', bound(r, B) && r.body.tokenHash !== first, true, why(r));
      r = await new Promise(resolve => {
        const x = new XMLHttpRequest();
        x.open('POST', api + '/api/header/echo?case=' + cid('xhr'));
        x.withCredentials = true;
        x.setRequestHeader('Authorization', A);
        x.setRequestHeader('Content-Type', 'application/json');
        x.onloadend = () => { let b = null; try { b = JSON.parse(x.responseText); } catch (e) {} resolve({ status: x.status, body: b }); };
        x.send('{"probe":1}');
      });
      check('xhr_post_header_bound', bound(r, A), true, why(r));
      r = await withHeader(B, api2 + '/api/header/echo?case=' + cid('cross_origin'));
      check('cross_origin_header_bound', bound(r, B), true, why(r));
      const preflight = await recorded('cross_origin', 2, 4000, true);
      check('cross_origin_request_was_preflighted', preflight.some(x => x.method === 'OPTIONS'), true, { count: preflight.length });
      r = await withHeader('Bearer x', api + '/api/header/echo?case=' + cid('too_short'));
      check('header_too_short_to_bind_is_rejected', r.status, 401, why(r));
      r = await echo(api + '/api/header/echo?case=' + cid('no_header'));
      check('header_route_without_the_header_is_accepted', r.status, 200, why(r));
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness) {
        // iOS: the publisher reads the header through its page script, so check what that script can and cannot see.
        r = await (async () => {
          try { const x = await fetch(new Request(api + '/api/header/echo?case=' + cid('request_object'), { headers: { Authorization: A }, credentials: 'include' })); return { status: x.status, body: await x.json() }; }
          catch (e) { return { status: 0, error: String(e) }; }
        })();
        check('request_object_header_bound', bound(r, A), true, why(r));
        const boundToA = r.body && r.body.tokenHash;
        // A synchronous XHR cannot wait for the publisher: it carries the JWT bound to A, and B does not match it.
        const sync = new XMLHttpRequest();
        sync.open('GET', api + '/api/header/echo?case=' + cid('sync_xhr'), false);
        sync.setRequestHeader('Authorization', B);
        try { sync.send(); } catch (e) {}
        check('limit_synchronous_xhr_is_not_rebound', sync.status, 401);
        // A frame from an origin the publisher does not allow: its request is not rebound, and the JWT stays bound to A.
        const C = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJoYXJuZXNzLWMifQ.harness-signature-c-' + run;
        const frameResult = await new Promise(resolve => {
          const timer = setTimeout(() => resolve({ timeout: true }), 8000);
          window.addEventListener('message', e => { if (e.data && e.data.headerFrame === cid('frame')) { clearTimeout(timer); resolve(e.data.result); } });
          const f = document.createElement('iframe');
          f.src = api2 + '/header-frame?case=' + encodeURIComponent(cid('frame')) + '&value=' + encodeURIComponent(C)
            + '&target=' + encodeURIComponent(api + '/api/header/echo?case=' + cid('frame_request'));
          document.body.appendChild(f);
        });
        check('frame_of_another_origin_cannot_rebind', frameResult && frameResult.status === 401 && frameResult.binding === 'mismatch', true, frameResult);
        r = await withHeader(A, api + '/api/header/echo?case=' + cid('after_frame'));
        check('binding_unchanged_after_the_frame', bound(r, A) && r.body.tokenHash === boundToA, true, why(r));
      }
      reportNative({ results, observations: obs });
      return;
    }
    obs.serverTime = (await (await fetch(api + '/time', { cache: 'no-store' })).json()).now;
    obs.clientSkewSeconds = Math.round((Date.now() / 1000 - obs.serverTime) * 1000) / 1000;
    obs.defaultRequestCredentials = (() => { try { return new Request(location.href).credentials; } catch (e) { return 'n/a'; } })();

    // 1. Basic transport variations (page fetch/XHR, same-origin and cross-origin same-site).
    let r = await echo(api + '/api/echo?case=' + cid('fetch_same_host'));
    check('fetch_same_host_accepted', r.status, 200, { tokenStatus: r.body && r.body.tokenStatus, remaining: r.body && r.body.remaining });
    obs.tokenInfo = r.body;
    r = await echo(api2 + '/api/echo?case=' + cid('fetch_other_port'));
    check('fetch_same_site_other_port_accepted', r.status, 200, { tokenStatus: r.body && r.body.tokenStatus });
    r = await echo(api2 + '/api/echo?case=' + cid('post_json'), { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{"a":1}' });
    check('fetch_post_json_with_preflight_accepted', r.status, 200);
    const pre = await recorded('post_json', 2, 4000, true);
    check('preflight_carried_no_cookie', pre.some(x => x.method === 'OPTIONS' && !x.cookiePresent), true, { count: pre.length });
    if (sameOriginPage) {
      r = await echo(api + '/api/echo?case=' + cid('plain_options'), { method: 'OPTIONS', credentials: 'omit' });
      check('ordinary_options_without_token_rejected', r.status, 401);
    }
    r = await xhr('GET', api + '/api/echo?case=' + cid('xhr_same_host'));
    check('xhr_same_host_accepted', r.status, 200);
    r = await xhr('POST', api2 + '/api/echo?case=' + cid('xhr_other_port'), { body: 'x=1' });
    check('xhr_same_site_other_port_accepted', r.status, 200);
    r = await xhr('GET', api + '/api/echo?case=' + cid('xhr_sync'), { async: false });
    check('xhr_synchronous_accepted', r.status, 200);

    // 2. Autonomous browser traffic (no fetch/XHR involvement at all).
    await loadImage(api + '/api/pixel.png?case=' + cid('img') + '&t=' + Date.now());
    const imgRec = (await recorded('img'))[0];
    check('img_subresource_accepted', accepted(imgRec), true, { status: imgRec && imgRec.tokenStatus });
    await new Promise(res => { const s = document.createElement('script'); s.onload = res; s.onerror = res; s.src = api + '/api/script.js?case=' + cid('script'); document.head.appendChild(s); });
    check('script_subresource_accepted', !!window.__approovScriptLoaded, true);
    const frameResult = await new Promise(res => {
      const timer = setTimeout(() => res({ timeout: true }), 8000);
      window.addEventListener('message', e => { if (e.data && e.data.approovFrame === cid('frame')) { clearTimeout(timer); res(e.data.result); } });
      const f = document.createElement('iframe'); f.src = api + '/api/frame.html?case=' + cid('frame'); document.body.appendChild(f);
    });
    const frameRec = (await recorded('frame'))[0];
    check('iframe_document_accepted', accepted(frameRec), true, { status: frameRec && frameRec.tokenStatus });
    check('iframe_fetch_accepted', frameResult && frameResult.status, 200, frameResult);
    await new Promise(res => {
      const f = document.createElement('iframe'); f.name = 'formTarget'; f.onload = res; document.body.appendChild(f);
      const form = document.createElement('form'); form.method = 'POST'; form.action = api2 + '/api/form?case=' + cid('form'); form.target = 'formTarget';
      const input = document.createElement('input'); input.name = 'x'; input.value = '1'; form.appendChild(input); document.body.appendChild(form); form.submit();
      setTimeout(res, 5000);
    });
    const formRec = (await recorded('form'))[0];
    check('form_post_accepted', accepted(formRec), true, { status: formRec && formRec.tokenStatus });
    const beaconSent = navigator.sendBeacon ? navigator.sendBeacon(api + '/api/echo?case=' + cid('beacon'), 'b') : false;
    const beaconRec = beaconSent ? (await recorded('beacon'))[0] : null;
    check('beacon_accepted', accepted(beaconRec), true, { sent: beaconSent, status: beaconRec && beaconRec.tokenStatus });
    const wsResult = await new Promise(res => {
      try {
        const ws = new WebSocket(api.replace('https:', 'wss:') + '/api/ws?case=' + cid('ws'));
        const t = setTimeout(() => { try { ws.close(); } catch (e) {} res('timeout'); }, 6000);
        ws.onopen = () => { clearTimeout(t); res('open'); }; ws.onerror = () => { clearTimeout(t); res('error'); };
      } catch (e) { res('exception ' + e); }
    });
    const wsRec = (await recorded('ws'))[0];
    check('websocket_handshake_accepted', accepted(wsRec), true, { ws: wsResult, status: wsRec && wsRec.tokenStatus });

    // 3. Protection controls: the backend rejects what it should.
    r = await echo(api + '/api/echo?case=' + cid('omit'), { credentials: 'omit' });
    check('request_without_cookie_rejected_401', r.status, 401, { tokenStatus: r.body && r.body.tokenStatus });
    check('token_hidden_from_document_cookie', document.cookie.includes('Approov'), false, { documentCookie: document.cookie });
    document.cookie = '__Host-Approov-Token=js-overwrite; Secure; Path=/';
    r = await echo(api + '/api/echo?case=' + cid('overwrite'));
    check('javascript_cannot_overwrite_token_cookie', r.status === 200 && r.body.tokenStatus !== 'malformed', true, { tokenStatus: r.body && r.body.tokenStatus });
    r = await echo(crossSite + '/api/echo?case=' + cid('cross_site'));
    check('cookie_not_sent_cross_site', r.status, 401, { tokenStatus: r.body && r.body.tokenStatus, httpStatus: r.status });
    const firstRec = (await recorded('fetch_same_host'))[0];
    check('no_approov_header_added_by_browser', firstRec ? firstRec.approovHeaderPresent : null, false);
    if (obs.tokenInfo) check('token_signature_or_mock_verified_or_reported', ['ok', 'unverified'].includes(obs.tokenInfo.tokenStatus), true, { signatureChecked: obs.tokenInfo.signatureChecked, mock: obs.tokenInfo.mock });

    // 3b. Session binding (Custom JWT mode): the token follows the session cookie, and a request never leaves with a
    // token for another session. /api/login sets a new HttpOnly session cookie; the backend rejects a mismatch.
    const binding = String(cfg.binding) === '1';
    if (binding) {
      const state = (x) => x.status + ':' + (x.body && x.body.bindingStatus);
      r = await echo(api + '/api/echo?case=' + cid('bind_before_login'));
      check('before_login_token_accepted_without_session', state(r), '200:no_session');
      r = await echo(api + '/api/login?case=' + cid('bind_login'));
      check('login_request_accepted', r.status, 200, { bindingStatus: r.body && r.body.bindingStatus });
      check('session_cookie_hidden_from_page', document.cookie.includes('sess='), false);
      r = await echo(api + '/api/echo?case=' + cid('bind_after_login'));
      check('first_request_after_login_is_bound', state(r), '200:ok');
      if (sameOriginPage) {
        // Pages usually call their API with a relative URL. It must be prepared like an absolute one: straight
        // after a session change, with no other request in between, it already carries the new binding.
        await echo(api + '/api/login?case=' + cid('bind_login_relative'));
        r = await echo('/api/echo?case=' + cid('bind_relative_fetch'));
        check('relative_url_fetch_after_session_change_is_bound', state(r), '200:ok');
        await echo(api + '/api/login?case=' + cid('bind_login_relative_xhr'));
        r = await xhr('GET', '/api/echo?case=' + cid('bind_relative_xhr'));
        check('relative_url_xhr_after_session_change_is_bound', state(r), '200:ok');
      }
      let group = await Promise.all([
        ...Array.from({ length: 6 }, (_, n) => echo((n % 2 ? api2 : api) + '/api/echo?case=' + cid('bind_burst') + '&i=' + n)),
        xhr('GET', api + '/api/echo?case=' + cid('bind_xhr')), xhr('POST', api2 + '/api/echo?case=' + cid('bind_xhr_post'), { body: 'x=1' })]);
      check('burst_after_login_all_bound', group.every(x => state(x) === '200:ok'), true, { states: group.map(state) });
      await loadImage(api + '/api/pixel.png?case=' + cid('bind_img') + '&t=' + Date.now());
      const boundImage = (await recorded('bind_img'))[0];
      check('img_subresource_bound', boundImage && boundImage.bindingStatus, 'ok');
      // A session change in the middle of traffic: the response of /api/login replaces the session cookie.
      r = await echo(api + '/api/login?case=' + cid('bind_relogin'));
      check('session_change_request_accepted', state(r), '200:ok');
      group = await Promise.all(Array.from({ length: 6 }, (_, n) => echo(api + '/api/echo?case=' + cid('bind_after_change') + '&i=' + n)));
      check('requests_after_session_change_all_bound', group.every(x => state(x) === '200:ok'), true, { states: group.map(state) });
      r = await echo(api + '/api/logout?case=' + cid('bind_logout'));
      check('logout_request_accepted', state(r), '200:ok');
      r = await echo(api + '/api/echo?case=' + cid('bind_after_logout'));
      check('request_after_logout_accepted', state(r), '200:no_session');
      // A login whose response is followed only by traffic the hook does not hold (images). Native code must notice
      // the new session cookie by itself: through the cookie-store observer, or by polling where that is silent.
      // Nothing else may ask native code to prepare in the meantime, so the images are only counted afterwards.
      await echo(api + '/api/login?case=' + cid('bind_login_unhooked'));
      for (let n = 0; n < 24; n++) {
        loadImage(api + '/api/pixel.png?case=' + cid('bind_unhooked') + '&i=' + n + '&t=' + Date.now());
        await sleep(150);
      }
      const loginRow = (await recorded('bind_login_unhooked'))[0];
      const unhookedRows = (await recorded('bind_unhooked', 24)).sort((x, y) => x.time - y.time);
      const firstBound = unhookedRows.find(x => x.bindingStatus === 'ok');
      const boundAfter = loginRow && firstBound ? Math.round((firstBound.time - loginRow.time) * 1000) : null;
      const laterRejected = firstBound ? unhookedRows.filter(x => x.time > firstBound.time && x.bindingStatus !== 'ok').length : null;
      obs.unhookedRebind = { ms: boundAfter, images: unhookedRows.length, rejectedBeforeRebind: unhookedRows.filter(x => !firstBound || x.time < firstBound.time).length, rejectedAfterRebind: laterRejected };
      check('unhooked_traffic_bound_after_login_within_3s', boundAfter !== null && boundAfter <= 3000 && laterRejected === 0, true, obs.unhookedRebind);
      // A session value too short to bind to (12 characters): the token carries no binding and the rule rejects it.
      await fetch(api + '/session-short', { cache: 'no-store', credentials: 'include' });
      r = await echo(api + '/api/echo?case=' + cid('bind_short'));
      check('session_value_too_short_is_rejected', state(r), '401:unbound');
      await fetch(api + '/session-clear', { cache: 'no-store', credentials: 'include' });
      r = await echo(api + '/api/echo?case=' + cid('bind_after_short'));
      check('request_after_short_session_cleared_accepted', state(r), '200:no_session');
      // Stay logged in for the rest of the run, so the bursts and the freshness loop run with a bound token.
      await echo(api + '/api/login?case=' + cid('bind_login_again'));
      r = await echo(api + '/api/echo?case=' + cid('bind_logged_in_again'));
      check('request_after_second_login_is_bound', state(r), '200:ok');
    }

    // 4. Concurrency: a burst must share one preparation and all succeed.
    const burst = await Promise.all(Array.from({ length: 12 }, (_, i) => echo(api + '/api/echo?case=' + cid('burst') + '&i=' + i)));
    check('concurrent_burst_all_accepted', burst.every(x => x.status === 200), true, { statuses: burst.map(x => x.status) });

    // 5. Freshness: run across token expiry boundaries. Hooked requests must never see a stale token.
    status('freshness loop ' + loopSeconds + 's');
    const t0 = Date.now(); let i = 0; const hookedResults = []; const autoResults = [];
    while (Date.now() - t0 < loopSeconds * 1000) {
      i++;
      hookedResults.push(await echo(api + '/api/echo?case=' + cid('loop_hooked') + '&i=' + i));
      autoResults.push(await loadImage(api + '/api/pixel.png?case=' + cid('loop_auto') + '&i=' + i + '&t=' + Date.now()));
      await sleep(1000);
    }
    const hookedRows = await recorded('loop_hooked', hookedResults.length); const autoRows = await recorded('loop_auto', autoResults.length);
    // Mock tokens are minted with the device clock while the backend judges them with its own clock. Emulators drift
    // by up to a second, so freshness is evaluated in device time: remaining (server) + measured client-server skew.
    const skew = Number(obs.clientSkewSeconds) || 0;
    // Preferred: remainingClient = exp - device send time (header or t= parameter), recorded by the backend per request.
    const deviceTime = (rows) => rows.forEach(x => {
      if (typeof x.remainingClient === 'number') { x.remainingDevice = x.remainingClient; x.expiredDevice = x.remainingDevice < 0; }
      else if (typeof x.remaining === 'number') { x.remainingDevice = Math.round((x.remaining + skew) * 1000) / 1000; x.expiredDevice = x.remainingDevice < 0; }
      else x.expiredDevice = x.tokenStatus === 'expired';
    });
    deviceTime(hookedRows); deviceTime(autoRows);
    const minRemaining = (rows) => rows.length ? Math.min(...rows.map(x => (typeof x.remainingDevice === 'number' ? x.remainingDevice : Infinity))) : null;
    const expectedRotations = Math.max(1, Math.floor(loopSeconds / lifetime));
    obs.loop = { iterations: i, hookedAccepted: hookedResults.filter(x => x.status === 200).length, hookedTotal: hookedResults.length,
                 autonomousAccepted: autoRows.filter(x => ['ok', 'unverified'].includes(x.tokenStatus)).length, autonomousTotal: autoRows.length,
                 autonomousMissingCookie: autoRows.filter(x => !x.cookiePresent).length, autonomousExpired: autoRows.filter(x => x.expiredDevice).length,
                 hookedExpired: hookedRows.filter(x => x.expiredDevice).length, clockSkewSeconds: skew,
                 autonomousExpiredServerClock: autoRows.filter(x => x.tokenStatus === 'expired').length, hookedExpiredServerClock: hookedRows.filter(x => x.tokenStatus === 'expired').length,
                 hookedMinRemaining: minRemaining(hookedRows), autonomousMinRemaining: minRemaining(autoRows),
                 distinctTokens: new Set(hookedRows.concat(autoRows).map(x => x.tokenHash).filter(Boolean)).size, expectedRotations,
                 hookedStatuses: hookedResults.map(x => x.status).join(''), autonomousPattern: autoRows.map(x => x.cookiePresent ? (x.tokenStatus === 'expired' ? 'E' : 'o') : '_').join('') };
    check('page_requests_never_expired_token', obs.loop.hookedExpired, 0, { minRemainingDeviceClock: obs.loop.hookedMinRemaining, expiredByServerClock: obs.loop.hookedExpiredServerClock, clockSkew: skew });
    check('autonomous_requests_never_expired_token', obs.loop.autonomousExpired, 0, { minRemainingDeviceClock: obs.loop.autonomousMinRemaining, expiredByServerClock: obs.loop.autonomousExpiredServerClock, missingCookie: obs.loop.autonomousMissingCookie, total: obs.loop.autonomousTotal });
    check('token_rotation_observed', obs.loop.distinctTokens >= expectedRotations, true, { distinct: obs.loop.distinctTokens, expected: expectedRotations });
    if (binding) {
      const states = (rows) => rows.reduce((all, x) => { all[x.bindingStatus] = (all[x.bindingStatus] || 0) + 1; return all; }, {});
      check('page_requests_stay_bound_across_token_rotation', hookedRows.every(x => x.bindingStatus === 'ok'), true, states(hookedRows));
      check('autonomous_requests_never_mismatch_the_session', autoRows.every(x => !x.cookiePresent || x.bindingStatus === 'ok'), true, states(autoRows));
      // A Custom JWT is renewed ahead of its expiry, so traffic the hook does not hold never meets a gap.
      const autoBound = autoRows.filter(x => accepted(x) && x.bindingStatus === 'ok').length;
      check('autonomous_requests_all_sent_accepted_and_bound', autoBound === autoResults.length && autoResults.every(Boolean), true,
            { acceptedAndBound: autoBound, sent: autoResults.length, loaded: autoResults.filter(Boolean).length });
      // Images only, for longer than a token lives: nothing asks native code to prepare, so the token these carry
      // is renewed by the publisher's own timer. Every one must be accepted, and the old token must never get close
      // to its expiry. The records are read afterwards, because reading them is itself a prepared request.
      status('images-only phase');
      const quietSent = []; const quietStart = Date.now();
      const quietSeconds = Math.min(lifetime + 4, 50);
      while (Date.now() - quietStart < quietSeconds * 1000) {
        quietSent.push(loadImage(api + '/api/pixel.png?case=' + cid('quiet') + '&i=' + quietSent.length + '&t=' + Date.now()));
        await sleep(400);
      }
      const quietLoaded = await Promise.all(quietSent);
      const quietRows = await recorded('quiet', quietSent.length); deviceTime(quietRows);
      const quietOk = quietRows.filter(x => accepted(x) && x.bindingStatus === 'ok').length;
      obs.quiet = { sent: quietSent.length, loaded: quietLoaded.filter(Boolean).length, acceptedAndBound: quietOk, minRemaining: minRemaining(quietRows),
                    distinctTokens: new Set(quietRows.map(x => x.tokenHash).filter(Boolean)).size };
      check('images_only_phase_all_accepted_across_a_renewal', quietOk === quietSent.length && quietLoaded.every(Boolean) && obs.quiet.distinctTokens >= (quietSeconds > lifetime ? 2 : 1), true, obs.quiet);
      check('images_only_phase_token_renewed_well_before_expiry', obs.quiet.minRemaining > 2, true, { minRemaining: obs.quiet.minRemaining });
    }
    if (hooked || universal) check('page_requests_all_accepted_with_per_request_preparation', obs.loop.hookedAccepted === obs.loop.hookedTotal, true, { accepted: obs.loop.hookedAccepted, total: obs.loop.hookedTotal });
    else check('page_requests_gap_bounded_backstop_only', obs.loop.hookedAccepted >= obs.loop.hookedTotal - expectedRotations - 1, true, { accepted: obs.loop.hookedAccepted, total: obs.loop.hookedTotal, boundaries: expectedRotations });
    if (universal) check('autonomous_requests_all_accepted_universal_preparation', obs.loop.autonomousMissingCookie, 0, { total: obs.loop.autonomousTotal });
    else check('autonomous_gap_bounded_backstop', obs.loop.autonomousMissingCookie <= expectedRotations + 1, true, { missing: obs.loop.autonomousMissingCookie, boundaries: expectedRotations });
  } catch (error) {
    results.push({ name: 'suite_exception', passed: false, error: String(error && error.stack || error) });
    log('EXCEPTION ' + error);
  }
  status('done: ' + results.filter(x => !x.passed).length + ' failed of ' + results.length);
  reportNative({ results, observations: obs });
})();

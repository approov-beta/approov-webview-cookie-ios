#
# MIT License
#
# Copyright (c) 2016-present, Approov Ltd.
#
# Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
# (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
# publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
# subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
# MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR
# ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH
# THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

"""Loopback-only HTTPS test API that enforces an Approov token carried in a cookie.

Every request under /api/ must carry a structurally valid, unexpired JWT in the
configured cookie. Signature verification happens when a secret is known:
  * mock tokens (iss = "approov-webview-mock") are verified with the shared mock secret
  * real Approov tokens (HS256) are verified when APPROOV_TOKEN_SECRET (base64) is set
  * real Custom JWTs (ES256) are verified when APPROOV_JWKS names a JWKS file with the keyset's
    public key (`approov keyset -getJWKS`); a `kid` that is not in the file is a bad signature
  * protected routes reject unverified tokens. With APPROOV_TOKEN_ISSUER set, real tokens must also carry that
    "iss" (Approov tokens have none unless the account adds one, so leave it unset for them).
Each request is recorded with its token freshness so the suite can prove that no
request ever arrived with a stale token.

Session binding (Custom JWT mode): the API applies the same rule as the edge. A request that
carries the session cookie is accepted only when the token has a `bind` claim and the session
value ends with it. Requests under /api/header/ are checked against the Authorization header instead
(header_binding_status, the same rule as cloudflare/waf-binding-rule-header.txt). /api/login and
/api/logout set and remove the session cookie. /session-short
sets a session value too short to bind to and /session-clear removes it; neither needs a token,
so the suite can always get out of the rejected state again.

"""
import base64
import hashlib
import math
import re
import hmac
import json
import os
import secrets
import ssl
import struct
import threading
import time
import zlib
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / '.runtime'
WEB = ROOT / 'web'
COOKIE_NAME = os.environ.get('APPROOV_COOKIE_NAME', '__Host-Approov-Token')
MOCK_SECRET = b'approov-webview-cookie-mock-secret'
REAL_SECRET = base64.b64decode(os.environ['APPROOV_TOKEN_SECRET']) if os.environ.get('APPROOV_TOKEN_SECRET') else None
LEEWAY = float(os.environ.get('APPROOV_LEEWAY', '0'))
JWKS = {k.get('kid'): k for k in json.loads(Path(os.environ['APPROOV_JWKS']).read_text()).get('keys', [])} if os.environ.get('APPROOV_JWKS') else None
SESSION_COOKIE = os.environ.get('SESSION_COOKIE_NAME', 'sess')
PORTS = (18843, 18844)
# The ports the pages use. HARNESS_LISTEN_PORTS (two ports, comma separated) makes the server listen elsewhere on the
# host, for a runner that maps the device's 18843 and 18844 to them, so that two harnesses can run side by side.
LISTEN_PORTS = tuple(int(port) for port in os.environ['HARNESS_LISTEN_PORTS'].split(',')) if os.environ.get('HARNESS_LISTEN_PORTS') else PORTS
ALLOWED_ORIGINS = {f'https://{h}:{p}' for h in ('localhost', '127.0.0.1') for p in PORTS} | {'null'}

lock = threading.Lock()
records = []
PNG = (b'\x89PNG\r\n\x1a\n' + struct.pack('>I', 13) + b'IHDR' + struct.pack('>IIBBBBB', 1, 1, 8, 6, 0, 0, 0))
PNG = PNG[:16] + PNG[16:] + struct.pack('>I', zlib.crc32(PNG[12:]) & 0xffffffff)
_raw = zlib.compress(b'\x00\x00\x00\x00\x00')
PNG += struct.pack('>I', len(_raw)) + b'IDAT' + _raw + struct.pack('>I', zlib.crc32(b'IDAT' + _raw) & 0xffffffff)
PNG += struct.pack('>I', 0) + b'IEND' + struct.pack('>I', zlib.crc32(b'IEND') & 0xffffffff)


def b64url_decode(part):
    return base64.urlsafe_b64decode(part + '=' * (-len(part) % 4))


def cookie_values(header, name):
    """Every value the Cookie header carries for `name`, in order (a browser can send several)."""
    values = []
    for part in (header or '').split(';'):
        key, _, value = part.strip().partition('=')
        if key == name:
            values.append(value)
    return values


def binding_status(cookie_header, bind):
    """The edge rule for session binding. `bind` is the token's claim (None when absent).

    no_session         no session cookie, or an empty one: nothing to bind to, accepted
    ok                 the session value ends with the token's `bind` claim, accepted
    unbound            a session cookie but no `bind` claim, rejected
    mismatch           the token is bound to another session, rejected
    duplicate_session  two session cookies: the edge and the origin could read different ones, rejected
    """
    sessions = cookie_values(cookie_header, SESSION_COOKIE)
    if len(sessions) > 1:
        return 'duplicate_session'
    if not sessions or sessions[0] == '':
        return 'no_session'
    if not isinstance(bind, str) or len(bind) < 8 or len(bind) > len(sessions[0]) // 2:
        return 'unbound'
    return 'ok' if sessions[0].endswith(bind) else 'mismatch'


# The shape the header rule allows: one scheme and one token (RFC 9110 token, then token68).
HEADER_SHAPE = re.compile(r"^[A-Za-z][A-Za-z0-9!#$%&'*+.^_`|~-]* [A-Za-z0-9._~+/-]+=*$")


def header_binding_status(values, bind):
    """The edge rule for header binding. `values` are the header's values in order, `bind` the token's claim.

    no_header         no header, or an empty one: nothing to bind to, accepted
    ok                the header value (with any "Bearer " prefix) ends with the token's `bind` claim, accepted
    bad_header        not exactly one scheme and one token (a comma, or text after the token), rejected
    unbound           a header but no usable `bind` claim, rejected
    mismatch          the token is bound to another value, rejected
    duplicate_header  the header twice, rejected
    """
    if len(values) > 1:
        return 'duplicate_header'
    if not values or values[0] == '':
        return 'no_header'
    if not HEADER_SHAPE.match(values[0]):
        return 'bad_header'
    if not isinstance(bind, str) or len(bind) < 8 or len(bind) > len(values[0]) // 2:
        return 'unbound'
    return 'ok' if values[0].endswith(bind) else 'mismatch'


def es256_valid(jwk, signing_input, signature):
    """True when `signature` (raw r||s, as in a JWS) is a valid ES256 signature by the P-256 key in `jwk`."""
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
    if jwk.get('kty') != 'EC' or jwk.get('crv') != 'P-256' or len(signature) != 64:
        return False
    numbers = ec.EllipticCurvePublicNumbers(int.from_bytes(b64url_decode(jwk['x']), 'big'), int.from_bytes(b64url_decode(jwk['y']), 'big'), ec.SECP256R1())
    try:
        numbers.public_key().verify(encode_dss_signature(int.from_bytes(signature[:32], 'big'), int.from_bytes(signature[32:], 'big')),
                                    signing_input, ec.ECDSA(hashes.SHA256()))
        return True
    except (InvalidSignature, ValueError):
        return False


def verify_token(token, now):
    """Return a freshness/validity record for the token string (may be None)."""
    if not token:
        return {'tokenStatus': 'missing'}
    parts = token.split('.')
    if len(parts) == 5:
        return {'tokenStatus': 'encrypted', 'note': 'JWE tokens cannot be inspected by this harness'}
    if len(parts) != 3:
        return {'tokenStatus': 'malformed'}
    try:
        header = json.loads(b64url_decode(parts[0]))
        claims = json.loads(b64url_decode(parts[1]))
        signature = b64url_decode(parts[2])
    except Exception as error:
        return {'tokenStatus': 'malformed', 'error': str(error)}
    if not isinstance(header, dict) or not isinstance(claims, dict):
        return {'tokenStatus': 'malformed'}
    result = {'alg': header.get('alg'), 'kid': header.get('kid'), 'iss': claims.get('iss'),
              'tokenHash': hashlib.sha256(token.encode()).hexdigest()[:12], 'tokenBytes': len(token)}
    exp = claims.get('exp')
    if type(exp) not in (int, float) or not math.isfinite(exp):
        result['tokenStatus'] = 'malformed'
        return result
    result['exp'] = exp
    result['bind'] = claims.get('bind')
    result['remaining'] = round(exp - now, 3)
    if isinstance(claims.get('iat'), (int, float)):
        result['age'] = round(now - claims['iat'], 3)
    signing_input = (parts[0] + '.' + parts[1]).encode()
    status = 'unverified'
    if header.get('alg') == 'HS256':
        if REAL_SECRET is None and JWKS is None and claims.get('iss') == 'approov-webview-mock':
            status = 'ok' if hmac.compare_digest(hmac.new(MOCK_SECRET, signing_input, hashlib.sha256).digest(), signature) else 'bad_signature'
            result['mock'] = True
        elif REAL_SECRET is not None:
            status = 'ok' if hmac.compare_digest(hmac.new(REAL_SECRET, signing_input, hashlib.sha256).digest(), signature) else 'bad_signature'
    elif header.get('alg') == 'ES256' and JWKS is not None:
        jwk = JWKS.get(header.get('kid'))
        status = 'ok' if jwk and es256_valid(jwk, signing_input, signature) else 'bad_signature'
    # Approov tokens and Custom JWTs carry no "iss" by default: check it only when an issuer is configured.
    if status == 'ok' and not result.get('mock') and os.environ.get('APPROOV_TOKEN_ISSUER') and claims.get('iss') != os.environ['APPROOV_TOKEN_ISSUER']:
        status = 'wrong_issuer'
    result['signatureChecked'] = status != 'unverified'
    if status != 'bad_signature' and exp + LEEWAY <= now:
        status = 'expired'
    result['tokenStatus'] = status
    return result


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    # ----- helpers -----
    def cors(self):
        origin = self.headers.get('Origin', '')
        if origin in ALLOWED_ORIGINS:
            self.send_header('Access-Control-Allow-Origin', origin)
            self.send_header('Access-Control-Allow-Credentials', 'true')
            self.send_header('Vary', 'Origin')

    def respond(self, status, body=b'', content_type='application/json', extra=None):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.cors()
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)

    def query(self):
        return {k: v[0] for k, v in parse_qs(urlsplit(self.path).query).items()}

    def record(self, data):
        with lock:
            records.append(data)
            with (RUNTIME / 'requests.jsonl').open('a') as f:
                f.write(json.dumps(data) + '\n')

    def protected(self):
        """Validate the cookie, record the request, and return (accepted, record)."""
        now = time.time()
        cookies = SimpleCookie()
        try:
            cookies.load(self.headers.get('Cookie', ''))
        except Exception:
            pass
        token = cookies[COOKIE_NAME].value if COOKIE_NAME in cookies else None
        verdict = verify_token(token, now)
        query = self.query()
        # Device-side send time: X-Client-Time header (fetch/XHR) or the t= query parameter (images and other
        # autonomous requests). remainingClient = exp - that time is independent of device/host clock skew.
        client_time = self.headers.get('X-Client-Time') or query.get('t')
        entry = {'time': now, 'case': query.get('case'), 'i': query.get('i'), 'method': self.command,
                 'path': urlsplit(self.path).path, 'port': self.server.public_port, 'host': self.headers.get('Host'),
                 'origin': self.headers.get('Origin'), 'referer': self.headers.get('Referer'), 'secFetchSite': self.headers.get('Sec-Fetch-Site'),
                 'secFetchDest': self.headers.get('Sec-Fetch-Dest'), 'cookiePresent': token is not None,
                 'cookieNames': sorted(cookies.keys()), 'approovHeaderPresent': bool(self.headers.get('Approov-Token')),
                 'contentType': self.headers.get('Content-Type'),
                 'clientSkew': round(now - int(client_time) / 1000, 3) if client_time and client_time.isdigit() else None,
                 'clientTime': int(client_time) / 1000 if client_time and client_time.isdigit() else None,
                 'remainingClient': round(verdict['exp'] - int(client_time) / 1000, 3) if client_time and client_time.isdigit() and isinstance(verdict.get('exp'), (int, float)) else None,
                 'userAgent': self.headers.get('User-Agent', '')[:160], **verdict}
        cookie_claim = entry.pop('bind', None)
        cookie_lines = '; '.join(self.headers.get_all('Cookie', []))
        token_count = len(cookie_values(cookie_lines, COOKIE_NAME))
        if entry['path'].lower().startswith('/api/header/'):
            entry['bindingStatus'] = header_binding_status(self.headers.get_all('Authorization', []), cookie_claim)
        else:
            entry['bindingStatus'] = binding_status(cookie_lines, cookie_claim)
        entry['bound'] = bool(cookie_claim)
        entry['bind'] = cookie_claim
        binding_ok = entry['bindingStatus'] in ('ok', 'no_session', 'no_header')
        # Why the request is refused, in the words the iOS harness uses: token_* or binding_*.
        reason = None
        if token_count > 1:
            reason = 'token_duplicate'
        elif verdict['tokenStatus'] != 'ok':
            reason = 'token_' + verdict['tokenStatus']
        elif not binding_ok:
            reason = 'binding_' + entry['bindingStatus']
        accepted = reason is None
        entry['reason'] = reason or 'accepted'
        self.record(entry)
        return accepted, entry

    # ----- verbs -----
    def do_OPTIONS(self):
        self.body = b''
        allowed_methods = ('GET', 'POST', 'PUT', 'DELETE')
        origins = self.headers.get_all('Origin', [])
        methods = self.headers.get_all('Access-Control-Request-Method', [])
        preflight = len(origins) == 1 and origins[0] in ALLOWED_ORIGINS and len(methods) == 1 and methods[0] in allowed_methods
        path = urlsplit(self.path).path
        if not preflight and (path == '/api' or path.startswith('/api/')):
            accepted, _ = self.protected()
            self.respond(204 if accepted else 401)
            return
        self.record({'time': time.time(), 'case': self.query().get('case'), 'method': 'OPTIONS', 'path': urlsplit(self.path).path,
                     'port': self.server.public_port, 'cookiePresent': bool(self.headers.get('Cookie')), 'tokenStatus': 'preflight'})
        self.send_response(204)
        self.send_header('Content-Length', '0')
        self.cors()
        self.send_header('Access-Control-Allow-Methods', ', '.join(allowed_methods))
        self.send_header('Access-Control-Allow-Headers', 'Content-Type, X-Client-Time, X-Requested-With, Authorization, X-Booking-Session')
        self.send_header('Access-Control-Max-Age', '0')
        self.end_headers()

    def do_POST(self):
        # One handler serves every request of a kept-alive connection, so the body is set for each request.
        self.body = self.rfile.read(int(self.headers.get('Content-Length', '0') or 0))
        self.route()

    do_PUT = do_POST
    do_HEAD = do_POST
    do_DELETE = do_POST

    def do_GET(self):
        self.body = b''
        self.route()

    def route(self):
        path = urlsplit(self.path).path
        if path in ('/', '/page'):
            self.respond(200, (WEB / 'page.html').read_bytes(), 'text/html; charset=utf-8')
        elif path == '/suite.js':
            self.respond(200, (WEB / 'suite.js').read_bytes(), 'text/javascript')
        elif path == '/header-frame':
            self.respond(200, (WEB / 'header-frame.html').read_bytes(), 'text/html; charset=utf-8')
        elif path == '/time':
            self.respond(200, json.dumps({'now': time.time()}).encode())
        elif path == '/requests':
            query = self.query()
            with lock:
                selected = [r for r in records if (not query.get('case') or r.get('case') == query['case'])
                            and (not query.get('since') or r['time'] >= float(query['since']))]
            self.respond(200, json.dumps(selected).encode())
        elif path == '/session-short':
            # 12 characters: under the 16 the publisher needs for an 8 character binding.
            self.respond(200, b'{"ok":true}', extra={'Set-Cookie': f'{SESSION_COOKIE}={secrets.token_urlsafe(9)}; Path=/; Secure; HttpOnly; SameSite=Lax'})
        elif path == '/session-clear':
            self.respond(200, b'{"ok":true}', extra={'Set-Cookie': f'{SESSION_COOKIE}=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0'})
        elif path == '/reset':
            with lock:
                records.clear()
            self.respond(200, b'{"reset":true}')
        elif path.lower().startswith('/api/'):
            self.api(path)
        else:
            self.respond(404, b'{"error":"not found"}')

    def api(self, path):
        if path == '/api/ws' and self.headers.get('Upgrade', '').lower() == 'websocket':
            accepted, entry = self.protected()
            if not accepted:
                self.respond(401, json.dumps({'error': 'approov', 'tokenStatus': entry['tokenStatus']}).encode())
                return
            key = self.headers.get('Sec-WebSocket-Key', '')
            accept = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            self.send_header('Sec-WebSocket-Accept', accept)
            self.end_headers()
            self.wfile.flush()
            # one text frame "ok" then a close frame
            self.wfile.write(b'\x81\x02ok' + b'\x88\x02\x03\xe8')
            self.wfile.flush()
            self.close_connection = True
            return
        accepted, entry = self.protected()
        if not accepted:
            self.respond(401, json.dumps({'error': 'approov', 'tokenStatus': entry['tokenStatus'], 'bindingStatus': entry['bindingStatus'],
                                          'reason': entry['reason'], 'remaining': entry.get('remaining')}).encode())
            return
        public = {k: entry.get(k) for k in ('tokenStatus', 'remaining', 'age', 'tokenHash', 'tokenBytes', 'signatureChecked', 'mock', 'cookiePresent',
                                            'port', 'host', 'secFetchSite', 'case', 'i', 'clientSkew', 'alg', 'kid', 'bindingStatus', 'bound', 'bind', 'reason')}
        if path == '/api/login':
            # A new session, as a login or a session refresh sets it: HttpOnly, so only native code can read it.
            session = secrets.token_urlsafe(32)
            self.respond(200, json.dumps({'ok': True, **public}).encode(), extra={'Set-Cookie': f'{SESSION_COOKIE}={session}; Path=/; Secure; HttpOnly; SameSite=Lax'})
        elif path == '/api/logout':
            self.respond(200, json.dumps({'ok': True, **public}).encode(), extra={'Set-Cookie': f'{SESSION_COOKIE}=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0'})
        elif path == '/api/pixel.png':
            self.respond(200, PNG, 'image/png')
        elif path == '/api/frame.html':
            case = self.query().get('case', 'frame')
            body = f'''<!doctype html><meta charset="utf-8"><body>frame<script>
fetch("/api/echo?case={case}-inner", {{credentials: "include", cache: "no-store"}})
  .then(r => r.json().then(b => ({{status: r.status, body: b}})))
  .catch(e => ({{status: 0, error: String(e)}}))
  .then(result => parent.postMessage({{approovFrame: "{case}", result}}, "*"));
</script></body>'''.encode()
            self.respond(200, body, 'text/html; charset=utf-8')
        elif path in ('/api/form', '/api/nav'):
            self.respond(200, b'<!doctype html><meta charset="utf-8"><body>accepted</body>', 'text/html; charset=utf-8')
        elif path == '/api/script.js':
            self.respond(200, b'window.__approovScriptLoaded = true;', 'text/javascript')
        else:
            self.respond(200, json.dumps({'ok': True, **public}).encode())


def main():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(RUNTIME / 'leaf.pem', RUNTIME / 'leaf-key.pem')
    (RUNTIME / 'requests.jsonl').write_text('')
    for public_port, port in zip(PORTS, LISTEN_PORTS):
        server = ThreadingHTTPServer((os.environ.get('HARNESS_BIND_ADDRESS', '127.0.0.1'), port), Handler)
        server.public_port = public_port
        server.daemon_threads = True
        server.socket = context.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print(f'Approov cookie harness API on HTTPS {LISTEN_PORTS}; cookie {COOKIE_NAME}; real-secret {"set" if REAL_SECRET else "absent (HS256 unverified)"}; '
          f'JWKS {"set" if JWKS is not None else "absent (ES256 unverified)"}; leeway {LEEWAY}s', flush=True)
    threading.Event().wait()


if __name__ == '__main__':
    main()

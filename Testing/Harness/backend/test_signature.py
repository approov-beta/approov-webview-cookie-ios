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

"""Checks the ES256 verification the harness API uses for real Custom JWTs. Run: python3 test_signature.py"""
import base64
import json
import os
import time

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

import server


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode()


def jwk_of(key, kid):
    numbers = key.public_key().public_numbers()
    return {'kty': 'EC', 'crv': 'P-256', 'kid': kid, 'x': b64url(numbers.x.to_bytes(32, 'big')), 'y': b64url(numbers.y.to_bytes(32, 'big'))}


def token(key, kid, claims):
    signing_input = b64url(json.dumps({'alg': 'ES256', 'typ': 'JWT', 'kid': kid}).encode()) + '.' + b64url(json.dumps({'iss': 'fixture-webview', **claims}).encode())
    r, s = decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
    return signing_input + '.' + b64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))


os.environ['APPROOV_TOKEN_ISSUER'] = 'fixture-webview'
now = time.time()
key, other = ec.generate_private_key(ec.SECP256R1()), ec.generate_private_key(ec.SECP256R1())
server.JWKS = {'webview': jwk_of(key, 'webview')}
good = token(key, 'webview', {'exp': now + 60, 'bind': 'abcdefgh'})
head, body, signature = good.split('.')
tampered = head + '.' + b64url(json.dumps({'exp': now + 6000, 'bind': 'abcdefgh'}).encode()) + '.' + signature
cases = [
    ('valid ES256 token', good, 'ok'),
    ('claims changed after signing', tampered, 'bad_signature'),
    ('signed by another key under the same kid', token(other, 'webview', {'exp': now + 60}), 'bad_signature'),
    ('incorrect issuer', token(key, 'webview', {'iss': 'another', 'exp': now + 60}), 'wrong_issuer'),
    ('kid that is not in the JWKS', token(key, 'native', {'exp': now + 60}), 'bad_signature'),
    ('truncated signature', head + '.' + body + '.' + signature[:40], 'bad_signature'),
    ('expired token with a valid signature', token(key, 'webview', {'exp': now - 5}), 'expired'),
]
failed = 0
for name, value, expected in cases:
    actual = server.verify_token(value, now)['tokenStatus']
    failed += actual != expected
    print(('PASS ' if actual == expected else 'FAIL ') + name + ('' if actual == expected else f': {actual}, expected {expected}'))
# Approov Custom JWTs carry no "iss" claim: with no issuer configured, a valid token without one is accepted.
del os.environ['APPROOV_TOKEN_ISSUER']
signing_input = b64url(json.dumps({'alg': 'ES256', 'typ': 'JWT', 'kid': 'webview'}).encode()) + '.' + b64url(json.dumps({'exp': now + 60}).encode())
r, s = decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
actual = server.verify_token(signing_input + '.' + b64url(r.to_bytes(32, 'big') + s.to_bytes(32, 'big')), now)['tokenStatus']
cases.append(None)
failed += actual != 'ok'
print(('PASS ' if actual == 'ok' else 'FAIL ') + 'no issuer configured: a valid token without "iss" is accepted' + ('' if actual == 'ok' else f': {actual}'))
server.JWKS = None
actual = server.verify_token(good, now)['tokenStatus']
failed += actual != 'unverified'
print(('PASS ' if actual == 'unverified' else 'FAIL ') + 'without a JWKS an ES256 token is reported as unverified')
print(f'{len(cases) + 1 - failed} of {len(cases) + 1} passed')
raise SystemExit(1 if failed else 0)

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

"""Checks the session-binding rule of the harness API (the same rule the edge applies). Run: python3 test_binding.py"""
import server

SESSION = 'session-value-with-plenty-of-characters-0123456789abcdefghij'
BIND = SESSION[-20:]
cases = [
    ('no session cookie, unbound token', '__Host-Approov-Token=t', None, 'no_session'),
    ('no session cookie, bound token', '__Host-Approov-Token=t', BIND, 'no_session'),
    ('empty session cookie', 'sess=; __Host-Approov-Token=t', None, 'no_session'),
    ('session matches the bind claim', f'sess={SESSION}; __Host-Approov-Token=t', BIND, 'ok'),
    ('session cookie but unbound token', f'sess={SESSION}; __Host-Approov-Token=t', None, 'unbound'),
    ('session cookie but empty bind claim', f'sess={SESSION}; __Host-Approov-Token=t', '', 'unbound'),
    ('token bound to another session', f'sess=another-session-with-plenty-of-padding-and-another-suffix; __Host-Approov-Token=t', BIND, 'mismatch'),
    ('bind claim longer than the session', 'sess=ij; __Host-Approov-Token=t', BIND, 'unbound'),
    ('seven matching characters', 'sess=' + 'a' * 20, 'a' * 7, 'unbound'),
    ('minimum length at exactly half', 'sess=' + 'a' * 16, 'a' * 8, 'ok'),
    ('floor of half an odd length', 'sess=' + 'a' * 17, 'a' * 8, 'ok'),
    ('over half an odd length', 'sess=' + 'a' * 17, 'a' * 9, 'unbound'),
    ('over half an even length', 'sess=' + 'a' * 16, 'a' * 9, 'unbound'),
    ('stolen token with its bind value sent first', f'sess={BIND}; sess=attacker-own-session; __Host-Approov-Token=t', BIND, 'duplicate_session'),
    ('two session cookies, second one matching', f'sess=attacker-own-session; sess={SESSION}', BIND, 'duplicate_session'),
    ('another cookie whose name ends with the session name', f'xsess={SESSION}; __Host-Approov-Token=t', BIND, 'no_session'),
]
failed = 0
for name, header, bind, expected in cases:
    actual = server.binding_status(header, bind)
    failed += actual != expected
    print(('PASS ' if actual == expected else 'FAIL ') + name + ('' if actual == expected else f': {actual}, expected {expected}'))
BEARER = 'Bearer eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.signature-0123456789abcdefghij'
HBIND = BEARER[-20:]
header_cases = [
    ('no header', [], HBIND, 'no_header'),
    ('empty header', [''], HBIND, 'no_header'),
    ('header matches the bind claim', [BEARER], HBIND, 'ok'),
    ('header but unbound token', [BEARER], None, 'unbound'),
    ('header but short claim', [BEARER], HBIND[-7:], 'unbound'),
    ('claim longer than half the header', ['Bearer ' + 'a' * 9], 'a' * 9, 'unbound'),
    ('token bound to another header value', ['Bearer another-token-with-enough-characters-zzzzzzzzzzzzzzzzzzzzz'], HBIND, 'mismatch'),
    ('header twice', [BEARER, BEARER], HBIND, 'duplicate_header'),
    ('own token, then text that ends with the stolen bind', ['Bearer attacker-own-token x' + HBIND], HBIND, 'bad_header'),
    ('own token, then a comma and the bound value', ['Bearer attacker-own-token, ' + BEARER[7:]], HBIND, 'bad_header'),
    ('trailing space', [BEARER + ' '], HBIND, 'bad_header'),
    ('no scheme', [BEARER[7:]], HBIND, 'bad_header'),
]
for name, values, bind, expected in header_cases:
    actual = server.header_binding_status(values, bind)
    failed += actual != expected
    print(('PASS ' if actual == expected else 'FAIL ') + name + ('' if actual == expected else f': {actual}, expected {expected}'))
total = len(cases) + len(header_cases)
print(f'{total - failed} of {total} passed')
raise SystemExit(1 if failed else 0)

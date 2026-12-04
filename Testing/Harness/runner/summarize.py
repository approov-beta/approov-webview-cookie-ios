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

"""Build Markdown tables from results/*.json and print them (also writes results/SUMMARY.md)."""
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1]
rows = []
for path in sorted((root / 'results').glob('*.json')):
    r = json.loads(path.read_text())
    checks = r.get('results', [])
    failed = [c['name'] for c in checks if not c.get('passed')]
    loop = (r.get('observations') or {}).get('loop') or {}
    stack = f"{r.get('platform')} {r.get('osVersion') or r.get('apiLevel')}" + (f" / WebView {r.get('webViewVersion')}" if r.get('webViewVersion') else '')
    rows.append({'file': path.name, 'stack': stack, 'mode': r.get('mode'), 'passed': len(checks) - len(failed), 'total': len(checks), 'failed': failed,
                 'pageAccepted': f"{loop.get('hookedAccepted')}/{loop.get('hookedTotal')}" if loop else '', 'autoAccepted': f"{loop.get('autonomousAccepted')}/{loop.get('autonomousTotal')}" if loop else '',
                 'autoPattern': loop.get('autonomousPattern', ''), 'minRemaining': min([x for x in (loop.get('hookedMinRemaining'), loop.get('autonomousMinRemaining')) if x is not None], default=''),
                 'tokens': loop.get('distinctTokens', ''), 'expired': (loop.get('hookedExpired', 0) or 0) + (loop.get('autonomousExpired', 0) or 0), 'skew': round(loop['clockSkewSeconds'], 3) if isinstance(loop.get('clockSkewSeconds'), (int, float)) else '', 'stats': r.get('publisherStats'), 'approov': r.get('approovFetchStatuses')})
lines = ['| Stack | Mode | Checks | Page requests accepted | Autonomous accepted | Expired tokens seen | Min remaining (s, device clock) | Clock skew (s) | Distinct tokens | Failed |', '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |']
for x in rows:
    lines.append(f"| {x['stack']} | `{x['mode']}` | {x['passed']}/{x['total']} | {x['pageAccepted']} | {x['autoAccepted']} | {x['expired']} | {x['minRemaining']} | {x['skew']} | {x['tokens']} | {', '.join(x['failed']) or '-'} |")
out = '\n'.join(lines)
(root / 'results/SUMMARY.md').write_text(out + '\n')
print(out)
for x in rows:
    print(f"{x['file']}: pattern={x['autoPattern']} stats={x['stats']} approov={x['approov']}")

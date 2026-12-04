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


"""Run the harness modes in a newly created simulator; delete that simulator afterwards.

usage: run_ios.py <ios-version> [mode ...] [--keep] [--lifetime N] [--loop N]
Real-SDK modes (real, realBound, realHeader, realLong) need APPROOV_CONFIG and (on simulators) APPROOV_DEV_KEY in the
environment, and an account with Custom JWTs. APPROOV_TOKEN_LIFETIME (seconds, default 300) tells the suite how long
the account's tokens live.
"""
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parents[1]          # <repo>/Testing/Harness
testing = root.parent                                 # <repo>/Testing
results = Path(os.environ.get('HARNESS_RESULTS_DIR', root / 'results'))
results.mkdir(parents=True, exist_ok=True)
flags = sys.argv[1:]
args = [a for i, a in enumerate(flags) if not a.startswith('--') and (i == 0 or not flags[i - 1].startswith('--'))]
version = args[0] if args else '27.0'
modes = args[1:] or ['mock', 'mockPersistent', 'mockFile', 'mockHTML', 'mockMulti', 'mockBound', 'mockBoundPersistent', 'mockHeader', 'mockHeaderRace', 'mockRejected']
lifetime = flags[flags.index('--lifetime') + 1] if '--lifetime' in flags else '20'
loop = flags[flags.index('--loop') + 1] if '--loop' in flags else '45'
runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-' + version.replace('.', '-')
device_type = 'com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro' if version.startswith('27') else 'com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro'
bundle = 'io.approov.webviewcookie.harness'
app = testing / 'HarnessApp/build/Build/Products/Debug-iphonesimulator/ApproovCookieHarness.app'


def run(*cmd, check=True):
    result = subprocess.run(cmd, text=True, capture_output=True)
    if check and result.returncode:
        raise RuntimeError(f'{cmd[:4]}: {result.stderr[-1600:]} {result.stdout[-1600:]}')
    return result.stdout.strip()


identifier = run('xcrun', 'simctl', 'create', 'Approov Cookie Harness ' + version, device_type, runtime)
print('created simulator', identifier, flush=True)
failed_modes = []
try:
    run('xcrun', 'simctl', 'boot', identifier)
    run('xcrun', 'simctl', 'bootstatus', identifier, '-b')
    run('xcrun', 'simctl', 'keychain', identifier, 'add-root-cert', str(root / '.runtime/ca.pem'))
    run('xcrun', 'simctl', 'install', identifier, str(app))
    for mode in modes:
        run('xcrun', 'simctl', 'terminate', identifier, bundle, check=False)
        data = Path(run('xcrun', 'simctl', 'get_app_container', identifier, bundle, 'data'))
        output = data / 'Documents/result.json'
        output.unlink(missing_ok=True)
        this_loop = loop if not mode.endswith('Long') else '330'
        launch = ['xcrun', 'simctl', 'launch', identifier, bundle, '--mode', mode, '--lifetime', lifetime, '--loop', this_loop]
        if mode.startswith('real'):
            config, devkey = os.environ.get('APPROOV_CONFIG'), os.environ.get('APPROOV_DEV_KEY')
            if not config:
                print(json.dumps({'os': version, 'mode': mode, 'skipped': 'set APPROOV_CONFIG (and APPROOV_DEV_KEY for simulators)'}), flush=True)
                continue
            launch += ['--approov-config', config] + (['--approov-devkey', devkey] if devkey else [])
            # What the suite is told a token lives (lifetime plus grace of the account); 315 s unless the account says otherwise.
            launch += ['--real-lifetime', os.environ.get('APPROOV_TOKEN_LIFETIME', '300')]
        run(*launch)
        end = time.monotonic() + int(this_loop) + 150
        while not output.exists() and time.monotonic() < end:
            time.sleep(0.5)
        if not output.exists():
            raise RuntimeError('no result for ' + mode)
        time.sleep(0.5)
        target = results / f'ios-{version}-{mode}.json'
        shutil.copyfile(output, target)
        result = json.loads(target.read_text())
        checks = result.get('results', [])
        failed = [c['name'] for c in checks if c.get('passed') is not True]
        if not checks or failed:
            failed_modes.append(mode)
        print(json.dumps({'os': version, 'mode': mode, 'checks': len(checks), 'failed': failed,
                          'loop': (result.get('observations') or {}).get('loop'), 'stats': result.get('publisherStats'),
                          'binding': result.get('bindingStats'), 'unhookedRebind': (result.get('observations') or {}).get('unhookedRebind'),
                          'approov': result.get('approovFetchStatuses')}), flush=True)
finally:
    if '--keep' not in flags:
        run('xcrun', 'simctl', 'shutdown', identifier, check=False)
        run('xcrun', 'simctl', 'delete', identifier, check=False)
        print('deleted simulator', identifier, flush=True)
    else:
        print('kept simulator', identifier, flush=True)

if failed_modes:
    raise SystemExit('Failed or empty harness results: ' + ', '.join(failed_modes))

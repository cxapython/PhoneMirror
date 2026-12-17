"""Collect notices from the resolved Cargo graph for the selected macOS target."""
import json
from pathlib import Path
import sys

helper = Path(__file__).resolve().parents[1] / 'Helpers' / 'PhoneHID'
for package in json.load(sys.stdin)['packages']:
    name = package['name']
    if name == 'phone-hid':
        continue
    print(f"\n--- {name} {package['version']} ({package['license']}) ---")
    print(package.get('repository') or '')
    source = Path(package['manifest_path']).parent
    files = [p for p in sorted(source.iterdir()) if p.is_file() and
             p.name.lower().startswith(('license', 'licence', 'copying', 'notice', 'copyright'))]
    if name in ('idevice', 'ns-keyed-archive'):
        files = [helper / f'{name}-LICENSE.txt']
    if name == 'plist-macro':
        # This MIT crate by the same author as idevice ships no standalone license.
        print('Copyright ' + ', '.join(package['authors']))
        print((helper / 'idevice-LICENSE.txt').read_text().split('\n', 1)[1])
        continue
    if not files:
        raise SystemExit(f'Missing license for {name}')
    for file in files:
        print(file.read_text(encoding='utf-8'))

#!/usr/bin/env python3
"""Cold official-browser check; never evaluate before successful tab discovery.

Only retires the extension profile's adapter, not the owner's Chrome process.
The page expression is constant and has no page/DOM side effects.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--profile', default='chrome')
    parser.add_argument('--evidence', required=True)
    parser.add_argument('--target-origin', required=True,
                        help='Exact origin of the authorized harmless test page; no arbitrary first-tab evaluation')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    cli = shutil.which('openclaw')
    if not cli:
        raise SystemExit('OpenClaw executable unavailable')
    report = {'profile': args.profile, 'steps': [], 'accepted': False}

    def command(name, argv, timeout=50):
        started = time.monotonic()
        try:
            process = subprocess.run(argv, cwd=root, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            report['steps'].append({'step': name, 'exitCode': 'timeout',
                                    'elapsedSeconds': round(time.monotonic() - started, 3)})
            report['failureStep'] = name
            raise RuntimeError('Command timed out') from None
        report['steps'].append({'step': name, 'exitCode': process.returncode,
                                'elapsedSeconds': round(time.monotonic() - started, 3)})
        if process.returncode:
            report['failureStep'] = name
            if 'connectOverCDP: Timeout' in process.stderr + process.stdout:
                report['failureKind'] = 'cdp_initialization_timeout'
            raise RuntimeError('Command failed')
        return json.loads(process.stdout)

    try:
        status = command('relay-status', [sys.executable, str(root / 'cli/agentctl.py'),
                         'browser-bridge', 'status', '--device', args.device])
        mode = (status.get('diagnostics') or {}).get('uplink_mode')
        report['uplinkMode'] = mode
        if status.get('connections') != 1 or not status.get('uplink_recent') or mode != 'duplex-v1':
            raise RuntimeError('Authenticated duplex connection required')
        base = [cli, 'browser', '--browser-profile', args.profile]
        command('cold-stop', base + ['stop', '--json'])
        discovered = command('cold-tabs', base + ['tabs', '--json'])
        tabs = discovered.get('tabs', []) if isinstance(discovered, dict) else discovered
        report['tabCount'] = len(tabs)
        origin = urlsplit(args.target_origin)
        if origin.scheme != 'https' or not origin.netloc or origin.path not in ('', '/') or origin.query or origin.fragment:
            raise RuntimeError('HTTPS test origin required')
        targets = [tab['targetId'] for tab in tabs if tab.get('targetId')
                   and tab.get('type', 'page') == 'page'
                   and (urlsplit(tab.get('url', '')).scheme, urlsplit(tab.get('url', '')).netloc)
                       == (origin.scheme, origin.netloc)]
        if not targets:
            raise RuntimeError('No explicit page target')
        value = command('page-constant', base + ['evaluate', '--target-id', targets[0],
                        '--fn', '() => 1', '--timeout-ms', '10000', '--json'])
        report['constantResultIsOne'] = value == 1 or isinstance(value, dict) and value.get('result') == 1
        report['accepted'] = report['constantResultIsOne']
    except (RuntimeError, ValueError, TypeError, KeyError) as error:
        report['failureType'] = type(error).__name__
        # Do not persist arbitrary CLI stderr, page titles, URLs or credentials.
    evidence = Path(args.evidence)
    evidence.parent.mkdir(parents=True, exist_ok=True)
    evidence.write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report))
    return 0 if report['accepted'] else 2


if __name__ == '__main__':
    sys.exit(main())

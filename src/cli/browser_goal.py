#!/usr/bin/env python3
"""Prepared native local-goal client; never dispatches individual CDP clicks."""
import argparse
import asyncio
import json
import os
from pathlib import Path
import stat
import sys
import time
import uuid

from agentctl import Client, ClientSession, ClientTimeout
from aiohttp import ClientError


def private_config(path):
    fd = os.open(Path(path).expanduser(), os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, 'r') as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError('Private owner operator config required')
        raw = handle.read(16385)
        if len(raw) > 16384:
            raise ValueError('Config limit')
        return json.loads(raw)


async def run(args):
    if args.check:
        print(json.dumps({'ready': True, 'modelCalls': 0, 'networkUsed': False}))
        return 0
    if not args.device:
        raise ValueError('Explicit device required')
    if (args.plan or args.setup) and not args.request_id:
        raise ValueError('Stable request ID required; inspect uncertain jobs, never replay under a new ID')
    config = private_config(args.config)
    async with ClientSession(timeout=ClientTimeout(total=180)) as session:
        client = Client(config, session)
        started = time.monotonic()
        if args.job:
            value = await client.request('GET', '/v1/jobs/' + args.job)
            if value.get('device') != args.device:
                raise ValueError('Job device mismatch')
        else:
            payload = {'op': 'browser_local_status'}
            if args.setup:
                payload = {'op': 'browser_local_setup', 'enable': args.setup == 'on'}
            elif args.plan:
                raw = Path(args.plan).read_bytes()
                if len(raw) > 12000:
                    raise ValueError('Plan limit')
                plan = json.loads(raw)
                if not isinstance(plan, dict):
                    raise ValueError('Plan must be an object')
                payload = {'op': 'browser_goal', 'plan': plan}
            value = await client.job(args.device, payload, args.request_id or uuid.uuid4().hex, wait=args.wait)
        result = {key: value[key] for key in ('id', 'state', 'result', 'note') if key in value}
        result['dispatchElapsedMs'] = round((time.monotonic() - started) * 1000)
        print(json.dumps(result, ensure_ascii=False))
        return 0 if value.get('state') == 'completed' else 2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', default='~/.config/@@lower@@-agent/operator.json')
    parser.add_argument('--device')
    parser.add_argument('--request-id')
    parser.add_argument('--wait', type=float, default=150)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true')
    mode.add_argument('--status', action='store_true')
    mode.add_argument('--setup', choices=('on', 'off'))
    mode.add_argument('--plan')
    mode.add_argument('--job')
    args = parser.parse_args()
    try:
        return asyncio.run(run(args))
    except (OSError, ValueError, RuntimeError, TimeoutError, ClientError) as error:
        # No raw HTTP errors, config, headers or credentials in operator output.
        print(json.dumps({'error': 'request_failed', 'kind': type(error).__name__,
                          'requestId': args.request_id or args.job, 'inspectExistingJob': True}))
        return 2


if __name__ == '__main__':
    sys.exit(main())

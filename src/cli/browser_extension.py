#!/usr/bin/env python3
"""Own extension operations over the existing durable authenticated device queue.

Device scope: never silently switch from the current user's computer to another
person's computer. Name whose computer and why, and obtain explicit confirmation
before that switch; existing technical access is not consent. Work on the current
user's computer within their request needs no extra connection-by-connection approval.
"""
import argparse
import asyncio
import json
from pathlib import Path
import sys
import time
import uuid

from aiohttp import ClientError, ClientSession, ClientTimeout
from agentctl import Client
from browser_goal import private_config


async def run(args):
    if args.action not in ('status', 'job') and not args.request_id:
        raise ValueError('Stable request ID required; inspect an unknown result, never replay it')
    payload = {'op': 'browser_extension_' + args.action}
    if args.action in ('start', 'goal', 'command'):
        if not args.connection:
            raise ValueError('Explicit browser/profile connection required')
        payload['connection'] = args.connection
    if args.action in ('command', 'end'):
        if not args.session:
            raise ValueError('Explicit native session required')
        payload['session'] = args.session
    if args.action in ('goal', 'command'):
        if not args.file:
            raise ValueError('JSON plan or command file required')
        raw = Path(args.file).read_bytes()
        if len(raw) > 16000:
            raise ValueError('Input limit')
        body = json.loads(raw)
        if not isinstance(body, dict):
            raise ValueError('Object required')
        payload['plan' if args.action == 'goal' else 'command'] = body
    config = private_config(args.config)
    async with ClientSession(timeout=ClientTimeout(total=180)) as session:
        client = Client(config, session)
        started = time.monotonic()
        if args.action == 'job':
            if not args.request_id:
                raise ValueError('Existing request ID required')
            value = await client.request('GET', '/v1/jobs/' + args.request_id)
            if value.get('device') != args.device:
                raise ValueError('Device mismatch')
        else:
            value = await client.job(args.device, payload, args.request_id or uuid.uuid4().hex, wait=150)
        output = {k: value[k] for k in ('id', 'state', 'result', 'note') if k in value}
        output['dispatchElapsedMs'] = round((time.monotonic() - started) * 1000)
        print(json.dumps(output, ensure_ascii=False))
        return 0 if value.get('state') == 'completed' else 2


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        'Parallel workers: start one native session per worker; retain its returned '
        'session and explicit connection. Check status.sessions and '
        'connections[].parallelSessions. End only your own session; do not use '
        'global computer Stop. See docs/BROWSER_PARALLEL_SESSIONS.md.'))
    parser.add_argument('action', choices=('status', 'start', 'command', 'end', 'goal', 'job'))
    parser.add_argument('--device', required=True)
    parser.add_argument('--config', default='~/.config/@@lower@@-agent/operator.json')
    parser.add_argument('--request-id')
    parser.add_argument('--connection')
    parser.add_argument('--session')
    parser.add_argument('--file')
    args = parser.parse_args()
    try:
        return asyncio.run(run(args))
    except (OSError, ValueError, RuntimeError, ClientError, TimeoutError) as error:
        print(json.dumps({'error': 'request_failed', 'kind': type(error).__name__,
                          'requestId': args.request_id, 'inspectExistingJob': True}))
        return 2


if __name__ == '__main__':
    sys.exit(main())

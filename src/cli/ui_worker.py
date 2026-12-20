#!/usr/bin/env python3
"""Prepared JSON-lines tool host for ONE native Codex subagent, not a model daemon.

stdout is bounded protocol only; stdin EOF, timeout, signals and fatal outcomes
close the outer ComputerTask. Never reconnect/replay this host after lost input.
"""
import argparse
import asyncio
import json
import math
import os
from pathlib import Path
import signal
import sys
import termios
import time

from aiohttp import ClientSession, ClientTimeout

from agentctl import Client
from computer_task import ComputerTask, VerificationMismatch, require_text

MAX_LINE = 16384
MAX_OUTPUT = 65536
MAX_NODES = 80
PROCESS_STARTED = time.monotonic()
ACTION_FIELDS = {
    'move': {'x', 'y', 'image_width'},
    'click': {'x', 'y', 'image_width', 'ref', 'button', 'count'},
    'drag': {'x', 'y', 'to_x', 'to_y', 'image_width'},
    'type': {'text'}, 'key': {'key'}, 'scroll': {'lines'}, 'wait': {'seconds'},
}


def emit(value):
    value = {'host_elapsed_seconds': round(time.monotonic() - PROCESS_STARTED, 6), **value}
    line = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(',', ':'))
    if len(line.encode()) > MAX_OUTPUT:
        raise ValueError('Protocol output exceeds bound')
    print(line, flush=True)


def safe_error(error):
    # Client.request embeds an upstream HTTP body in RuntimeError. It is data,
    # not safe diagnostics: neither that body nor arbitrary native errors go out.
    return type(error).__name__ + ': command failed; no replay; inspect protected job records'


def observation_view(snapshot, identity=False):
    return ({key: snapshot[key] for key in ('app', 'pid', 'snapshot') if key in snapshot}
            if identity else compact(snapshot))


def compact(snapshot):
    """Bound AX output, preserving full available strings and paths for verification."""
    result = {key: snapshot[key] for key in ('app', 'pid', 'snapshot', 'truncated')
              if key in snapshot}
    nodes = []

    def walk(node, path):
        if not isinstance(node, dict) or len(nodes) >= MAX_NODES:
            return
        item = {'path': path}
        for key in ('role', 'title', 'description', 'value', 'ref', 'truncated'):
            if key in node:
                item[key] = node[key]
        if 'actions' in node:
            item['actions'] = node['actions'][:8]
        nodes.append(item)
        for index, child in enumerate(node.get('children', [])):
            walk(child, path + ['children', index])

    walk(snapshot.get('tree'), ['tree'])
    result['nodes'] = nodes
    # Native strings can each be hundreds of characters: trim NODES, never values.
    while len(json.dumps(result, ensure_ascii=False).encode()) > MAX_OUTPUT - 4096:
        nodes.pop()
        result['output_truncated'] = True
    return result


def validate_expect(expect):
    if not isinstance(expect, list) or not 1 <= len(expect) <= 8:
        raise ValueError('expect requires 1..8 exact text assertions')
    for assertion in expect:
        if not isinstance(assertion, dict) or set(assertion) != {'path', 'equals'}:
            raise ValueError('Each assertion requires only path and equals')
        path, expected = assertion['path'], assertion['equals']
        if (not isinstance(path, list) or not 1 <= len(path) <= 24
                or (path != ['app'] and (path[0] != 'tree' or len(path) < 2
                    or path[-1] not in ('value', 'title', 'description', 'role')))
                or any(type(part) not in (str, int) for part in path)
                or any(isinstance(part, int) and part < 0 for part in path)
                or not isinstance(expected, str) or len(expected) > 300):
            raise ValueError('Assertions need a bounded AX path and exact string')
    return expect


def verify(snapshot, expect):
    for assertion in expect:
        actual = snapshot
        try:
            for part in assertion['path']:
                actual = actual[part]
        except (KeyError, IndexError, TypeError):
            raise VerificationMismatch('Expected AX field is absent') from None
        # The native driver truncates values at 300 and title/description at 240.
        # Equality at that bound is ambiguous, never certify a matching prefix.
        limit = 300 if assertion['path'][-1] == 'value' else 240
        if isinstance(actual, str) and len(actual) >= limit:
            raise VerificationMismatch('Native AX field may be truncated; exact verification unavailable')
        require_text(actual, assertion['equals'])


def validate_command(command):
    if not isinstance(command, dict):
        raise ValueError('Command must be an object')
    identifier = command.get('id')
    if type(identifier) not in (str, int) or len(str(identifier)) > 64:
        raise ValueError('A unique bounded string/integer id is required')
    op = command.get('op')
    fields = {
        'observe': {'expect', 'view'}, 'action': {'steps', 'expect'},
        'think': {'seconds'}, 'recover': {'expect'}, 'stop': set(),
    }
    if op not in fields or set(command) - {'id', 'op'} - fields[op]:
        raise ValueError('Unknown operation or unexpected fields')
    if 'view' in command and command['view'] not in ('identity', 'ax'):
        raise ValueError('Observation view must be identity or ax')
    if 'expect' in command:
        validate_expect(command['expect'])
    if op == 'recover' and 'expect' not in command:
        raise ValueError('Recovery requires fresh exact AX assertions')
    if op == 'think':
        seconds = command.get('seconds', 600)
        if type(seconds) not in (int, float) or not math.isfinite(seconds) or not 1 <= seconds <= 600:
            raise ValueError('Thinking pause must be 1..600 seconds')
    if op == 'action':
        steps = command.get('steps')
        if not isinstance(steps, list) or not 1 <= len(steps) <= 8:
            raise ValueError('A short batch requires 1..8 steps')
        for step in steps:
            if not isinstance(step, dict) or step.get('op') not in ACTION_FIELDS:
                raise ValueError('Unsupported action')
            if set(step) - {'op'} - ACTION_FIELDS[step['op']]:
                raise ValueError('Unexpected action fields; lifecycle/session/app cannot be overridden')
            if step['op'] == 'type' and (not isinstance(step.get('text'), str) or len(step['text'].encode('utf-16-le')) > 16384):
                raise ValueError('type requires at most 8192 UTF-16 units')
            if step['op'] == 'key' and (not isinstance(step.get('key'), str) or len(step['key']) > 80):
                raise ValueError('key requires a bounded key string')
            if step['op'] == 'click' and 'ref' in step and (not isinstance(step['ref'], str) or not step['ref'].startswith('@')):
                raise ValueError('AX clicks require a qualified snapshot ref')
            for key, value in step.items():
                if key in ('x', 'y', 'to_x', 'to_y', 'image_width', 'count', 'lines', 'seconds'):
                    if type(value) not in (int, float) or not math.isfinite(value):
                        raise ValueError('Action numeric fields must be finite numbers')
            if step['op'] == 'wait' and not 0 <= step.get('seconds', 1) <= 10:
                raise ValueError('Worker wait is bounded to 0..10 seconds')
    return command


class Worker:
    def __init__(self, task, reader, *, idle=120, duration=600, max_commands=100):
        self.task, self.reader = task, reader
        self.idle, self.duration, self.max_commands = idle, duration, max_commands
        self.seen = set()

    async def inspect(self, identity=False):
        return await self.task.action('inspect', app=self.task.app, limit=20 if identity else MAX_NODES)

    async def dispatch(self, command):
        await self.task.check_authority()
        op = command['op']
        if op == 'stop':
            return None
        if op == 'think':
            return await self.task.think(command.get('seconds', 600))
        if op == 'recover':
            def predicate(snapshot):
                verify(snapshot, command['expect'])
                return True
            try:
                return {'recovered': await self.task.recover(predicate)}
            except VerificationMismatch as error:
                return {'recovered': False, 'error': str(error)}

        async def phase(task):
            for step in command.get('steps', []):
                await task.action(step['op'], **{key: value for key, value in step.items() if key != 'op'})
            snapshot = await self.inspect(command.get('view') == 'identity')
            if 'expect' in command:
                verify(snapshot, command['expect'])
            return observation_view(snapshot, command.get('view') == 'identity')

        if self.task.state == 'recovering':
            if op == 'action':
                return {'ok': False, 'error': 'Input blocked until fresh recovery assertions pass'}
            # Observation is allowed in recovery, but must not silently clear it.
            snapshot = await self.inspect(command.get('view') == 'identity')
            if 'expect' in command:
                try:
                    verify(snapshot, command['expect'])
                except VerificationMismatch as error:
                    return {'ok': False, 'error': str(error),
                            'observation': observation_view(snapshot, command.get('view') == 'identity')}
            observation = observation_view(snapshot, command.get('view') == 'identity')
            return {'ok': True, 'observation': observation}
        result = await self.task.phase(op, phase)
        return {'ok': result.ok, 'observation': result.value,
                'error': None if result.ok else 'Native rejection or exact verification mismatch; observe and recover'}

    async def run(self):
        deadline = time.monotonic() + self.duration
        emit({'event': 'ready', 'session': self.task.session, 'state': self.task.state,
              'limits': {'commands': self.max_commands, 'duration_seconds': self.duration,
                         'idle_seconds': self.idle, 'steps_per_batch': 8, 'ax_nodes': MAX_NODES}})
        for _ in range(self.max_commands):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return 'duration_limit', None
            try:
                line = await asyncio.wait_for(self.reader.readline(), min(self.idle, remaining))
            except asyncio.TimeoutError:
                return 'idle_or_duration_limit', None
            if not line:
                return 'eof', None
            if len(line) > MAX_LINE or not line.endswith(b'\n'):
                raise ValueError('Command line too large or incomplete')
            command = None
            try:
                command = validate_command(json.loads(line))
                if command['id'] in self.seen:
                    raise ValueError('Duplicate command id; not replayed')
                self.seen.add(command['id'])
            except (ValueError, TypeError) as error:
                emit({'event': 'invalid_command', 'error': str(error)[:300]})
                continue
            # A command interrupted while in-flight has an unknown outcome. Let it
            # terminate the host and whole-task authority, never process another.
            result = await asyncio.wait_for(self.dispatch(command), max(.001, deadline - time.monotonic()))
            if command['op'] == 'stop':
                return 'requested', command['id']
            emit({'event': 'result', 'id': command['id'], 'state': self.task.state, 'result': result})
        return 'command_limit', None


class BoundedClient(Client):
    async def job(self, device, payload, request_id=None, wait=20):
        return await super().job(device, payload, request_id=request_id, wait=wait)


async def serve(client, reader, args):
    task = ComputerTask(client, args.device, args.app, args.why_gui)
    entered, reason, identifier, error = False, 'failed', None, None
    try:
        await task.__aenter__()
        entered = True
        reason, identifier = await Worker(task, reader, idle=args.idle_seconds,
                                         duration=args.duration_seconds,
                                         max_commands=args.max_commands).run()
    except asyncio.CancelledError:
        reason, error = 'signal', 'Worker interrupted; no input is replayed'
    except Exception as failure:
        error = safe_error(failure)
    finally:
        if entered:
            try:
                await asyncio.wait_for(task.__aexit__(RuntimeError if error else None,
                                                     RuntimeError(error) if error else None, None), 25)
            except Exception as failure:
                task.state = 'stop_unconfirmed'
                error = error or type(failure).__name__ + ': cleanup unconfirmed'
        emit({'event': 'closed', 'id': identifier, 'reason': reason, 'state': task.state,
              'stop_confirmed': entered and task.state in ('finished', 'failed'),
              'error': error})
    return 0 if not error and task.state in ('finished', 'cancelled') else 2


async def run(args):
    config_path = Path(args.config).expanduser()
    if config_path.stat().st_mode & 0o077:
        raise ValueError('Operator config must not be accessible to group/others')
    config = json.loads(config_path.read_text())
    if args.check:
        emit({'event': 'prepared', 'network_used': False, 'gui_started': False,
              'protocol': 'jsonl-v1', 'model': 'native Codex subagent only'})
        return 0
    if not all(isinstance(value, str) and value.strip() for value in (args.device, args.app, args.why_gui)):
        raise ValueError('--device, --app and --why-gui are required')
    reader = asyncio.StreamReader(limit=MAX_LINE)
    protocol = asyncio.StreamReaderProtocol(reader)
    loop = asyncio.get_running_loop()
    terminal = None
    if sys.stdin.isatty():
        terminal = termios.tcgetattr(sys.stdin.fileno())
        quiet = termios.tcgetattr(sys.stdin.fileno())
        quiet[3] &= ~termios.ECHO
        termios.tcsetattr(sys.stdin.fileno(), termios.TCSANOW, quiet)
    transport = None
    current = asyncio.current_task()
    try:
        transport, _ = await loop.connect_read_pipe(lambda: protocol, sys.stdin.buffer)
        for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            loop.add_signal_handler(signum, current.cancel)
        async with ClientSession(timeout=ClientTimeout(total=20)) as session:
            return await serve(BoundedClient(config, session), reader, args)
    finally:
        if transport is not None:
            transport.close()
        if terminal is not None:
            termios.tcsetattr(sys.stdin.fileno(), termios.TCSANOW, terminal)
        for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            loop.remove_signal_handler(signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--config', default=os.path.expanduser('~/.config/@@lower@@-agent/operator.json'))
    parser.add_argument('--check', action='store_true', help='Check local preparation only; no network/GUI')
    parser.add_argument('--device')
    parser.add_argument('--app')
    parser.add_argument('--why-gui', help='Why terminal/API/text alternatives cannot complete this GUI task')
    parser.add_argument('--idle-seconds', type=int, choices=range(1, 601), default=120, metavar='1..600')
    parser.add_argument('--duration-seconds', type=int, choices=range(1, 1801), default=600, metavar='1..1800')
    parser.add_argument('--max-commands', type=int, choices=range(1, 501), default=100, metavar='1..500')
    args = parser.parse_args()
    try:
        return asyncio.run(run(args))
    except Exception as error:
        # Never print config, headers, tokens or full server responses.
        emit({'event': 'fatal', 'error': type(error).__name__})
        return 2


if __name__ == '__main__':
    sys.exit(main())

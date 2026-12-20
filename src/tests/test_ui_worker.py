import asyncio
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

from aiohttp import web

sys.path.insert(0, str(Path(__file__).parents[1] / 'cli'))
from ui_worker import (MAX_OUTPUT, compact, serve, validate_command, verify)
from computer_task import VerificationMismatch
from test_computer_task import FakeClient


PROJECT = Path(__file__).parents[1]


class FixtureClient(FakeClient):
    def __init__(self):
        super().__init__()
        self.text = 'old-name.png'
        self.cancel_at_check = False

    async def job(self, device, payload):
        if payload['op'] == 'computer_status' and self.cancel_at_check and self.active:
            self.active = False
        result = await super().job(device, payload)
        if result['state'] != 'completed':
            return result
        if payload['op'] == 'computer_type':
            self.text = payload['text']
        elif payload['op'] == 'computer_inspect':
            result['result'] = {'app': 'Fixture', 'pid': 42, 'snapshot': 'fresh',
                                'tree': {'role': 'AXWindow', 'title': 'Fixture', 'children': [
                                    {'role': 'AXTextField', 'value': self.text, 'ref': '@fresh:e2'}]}}
        return result


def args(**changes):
    return SimpleNamespace(device='fixture-device', app='Fixture', why_gui='Fixture-only GUI test',
                           **{'idle_seconds': .1, 'duration_seconds': 2, 'max_commands': 30, **changes})


def assertion(text):
    return [{'path': ['tree', 'children', 0, 'value'], 'equals': text}]


class WorkerTests(unittest.IsolatedAsyncioTestCase):
    async def execute(self, client, commands, eof=True, **limits):
        reader = asyncio.StreamReader()
        reader.feed_data((''.join(json.dumps(command) + '\n' for command in commands)).encode())
        if eof:
            reader.feed_eof()
        output = io.StringIO()
        with redirect_stdout(output):
            status = await serve(client, reader, args(**limits))
        return status, [json.loads(line) for line in output.getvalue().splitlines()]

    async def test_one_lifetime_recovery_exact_verification_and_no_dependent_input(self):
        client = FixtureClient()
        commands = [
            {'id': 'mismatch', 'op': 'observe', 'expect': assertion('wanted.png')},
            {'id': 'blocked', 'op': 'action', 'steps': [{'op': 'type', 'text': 'not allowed'}]},
            {'id': 'observe', 'op': 'observe'},
            {'id': 'think', 'op': 'think', 'seconds': 60},
            {'id': 'wrong', 'op': 'recover', 'expect': assertion('wanted.png')},
            {'id': 'recover', 'op': 'recover', 'expect': assertion('old-name.png')},
            {'id': 'input', 'op': 'action', 'steps': [{'op': 'type', 'text': 'wanted.png'}],
             'expect': assertion('wanted.png')},
            {'id': 'stop', 'op': 'stop'},
        ]
        code, records = await self.execute(client, commands)
        self.assertEqual(code, 0)
        states = {r.get('id'): r.get('state') for r in records}
        self.assertEqual(states['think'], 'recovering')
        self.assertEqual(states['wrong'], 'recovering')
        self.assertEqual(states['recover'], 'thinking')
        self.assertEqual(states['input'], 'thinking')
        self.assertEqual(records[-1]['id'], 'stop')
        self.assertTrue(records[-1]['stop_confirmed'])
        operations = [call['op'] for call in client.calls]
        self.assertEqual(operations.count('computer_start'), 1)
        self.assertEqual(operations.count('computer_stop'), 1)
        self.assertEqual(operations.count('computer_type'), 1)
        self.assertFalse(client.active)

    async def test_unknown_outcome_terminates_without_next_action_or_replay(self):
        client = FixtureClient()
        client.unknown = 'computer_click'
        code, records = await self.execute(client, [
            {'id': 1, 'op': 'action', 'steps': [{'op': 'click', 'ref': '@fresh:e2'},
                                             {'op': 'type', 'text': 'must not run'}]},
            {'id': 2, 'op': 'action', 'steps': [{'op': 'click', 'ref': '@fresh:e2'}]},
        ])
        self.assertEqual(code, 2)
        self.assertIn('UncertainOutcome', records[-1]['error'])
        self.assertTrue(records[-1]['stop_confirmed'])
        self.assertEqual([c['op'] for c in client.calls].count('computer_click'), 1)
        self.assertNotIn('computer_type', [c['op'] for c in client.calls])

    async def test_rejected_batch_stops_first_failed_step_keeps_session(self):
        client = FixtureClient()
        client.reject = 'computer_click'
        code, records = await self.execute(client, [
            {'id': 1, 'op': 'action', 'steps': [{'op': 'click', 'ref': '@stale:e2'},
                                             {'op': 'type', 'text': 'must not run'}]},
            {'id': 2, 'op': 'observe', 'view': 'identity'},
            {'id': 3, 'op': 'stop'},
        ])
        self.assertEqual(code, 0)
        self.assertEqual(records[1]['state'], 'recovering')
        self.assertEqual(records[2]['result']['observation']['app'], 'Fixture')
        self.assertNotIn('tree', records[2]['result']['observation'])
        self.assertNotIn('computer_type', [c['op'] for c in client.calls])

    async def test_local_cancel_never_stops_other_authority_or_reacquires(self):
        client = FixtureClient()
        client.cancel_at_check = True
        code, records = await self.execute(client, [
            {'id': 1, 'op': 'action', 'steps': [{'op': 'type', 'text': 'forbidden'}]},
        ])
        self.assertEqual(code, 2)
        self.assertEqual(records[-1]['state'], 'cancelled')
        operations = [c['op'] for c in client.calls]
        self.assertEqual(operations.count('computer_start'), 1)
        self.assertNotIn('computer_type', operations)
        self.assertNotIn('computer_stop', operations)

    async def test_duplicate_ids_cannot_repeat_input(self):
        client = FixtureClient()
        action = {'id': 1, 'op': 'action', 'steps': [{'op': 'type', 'text': 'once'}]}
        code, records = await self.execute(client, [action, action])
        self.assertEqual(code, 0)
        self.assertEqual(records[-2]['event'], 'invalid_command')
        self.assertEqual([c['op'] for c in client.calls].count('computer_type'), 1)

    async def test_eof_idle_and_command_limit_all_release_authority(self):
        for changes, commands, eof, reason in [
            ({}, [], True, 'eof'),
            ({'idle_seconds': .01}, [], False, 'idle_or_duration_limit'),
            ({'max_commands': 1}, [{'id': 1, 'op': 'observe'}], True, 'command_limit'),
        ]:
            with self.subTest(reason=reason):
                client = FixtureClient()
                code, records = await self.execute(client, commands, eof=eof, **changes)
                self.assertEqual(code, 0)
                self.assertEqual(records[-1]['reason'], reason)
                self.assertTrue(records[-1]['stop_confirmed'])
                self.assertFalse(client.active)

    async def test_lost_cleanup_ack_is_not_reported_as_success(self):
        client = FixtureClient()
        client.unknown = 'computer_stop'
        code, records = await self.execute(client, [])
        self.assertEqual(code, 2)
        self.assertEqual(records[-1]['state'], 'stop_unconfirmed')
        self.assertFalse(records[-1]['stop_confirmed'])

    async def test_upstream_error_body_is_not_emitted(self):
        client = FixtureClient()
        original = client.job

        async def fail(device, payload):
            if payload['op'] == 'computer_inspect':
                raise RuntimeError('HTTP 403: upstream-secret-must-not-leak')
            return await original(device, payload)

        client.job = fail
        code, records = await self.execute(client, [{'id': 1, 'op': 'observe'}])
        self.assertEqual(code, 2)
        self.assertNotIn('upstream-secret', json.dumps(records))
        self.assertTrue(records[-1]['stop_confirmed'])

    def test_exact_assertions_refuse_prefix_duplicate_extension_and_truncated_ax(self):
        for value, expected in [('oldwanted.png', 'wanted.png'), ('wanted.png.png', 'wanted.png'),
                                ('x' * 300, 'x' * 300)]:
            with self.subTest(value=value):
                with self.assertRaises(VerificationMismatch):
                    verify({'tree': {'value': value}}, [{'path': ['tree', 'value'], 'equals': expected}])
        verify({'tree': {'value': 'Смаи\u0306лик'}}, [{'path': ['tree', 'value'], 'equals': 'Смайлик'}])

    def test_protocol_cannot_override_authority_or_inject_lifecycle(self):
        for command in [
            {'id': 1, 'op': 'start'}, {'id': 1, 'op': 'recover'},
            {'id': 1, 'op': 'action', 'steps': [{'op': 'stop'}]},
            {'id': 1, 'op': 'action', 'steps': [{'op': 'type', 'text': 'x', 'session': 'other'}]},
            {'id': 1, 'op': 'action', 'steps': [{'op': 'click', 'x': float('nan'), 'y': 2}]},
        ]:
            with self.subTest(command=command):
                with self.assertRaises(ValueError):
                    validate_command(command)

    def test_ax_output_is_bounded_and_does_not_shorten_values_into_false_matches(self):
        snapshot = {'tree': {'role': 'AXWindow', 'children': [
            {'value': '\x01' * 300, 'title': '\x01' * 240} for _ in range(300)]}}
        observation = compact(snapshot)
        self.assertLess(len(json.dumps(observation).encode()), MAX_OUTPUT - 4096)
        self.assertTrue(observation['output_truncated'])
        self.assertEqual(observation['nodes'][1]['value'], '\x01' * 300)


class WorkerSubprocessTests(unittest.IsolatedAsyncioTestCase):
    async def test_real_launcher_jsonl_pipe_eof_signal_and_protocol_with_fake_http_device(self):
        # Real Client HTTP contract + launcher/stdin/stdout, no Mac or real config.
        fixture = FixtureClient()
        jobs = {}

        async def post(request):
            body = await request.json()
            self.assertEqual(body['device'], 'fixture-device')
            self.assertEqual(request.headers['X-Agent-Token'], 'fixture-only')
            result = await fixture.job(body['device'], body['payload'])
            jobs[body['id']] = {'id': body['id'], **result}
            return web.json_response({'id': body['id']})

        async def get(request):
            return web.json_response(jobs[request.match_info['id']])

        app = web.Application()
        app.router.add_post('/v1/jobs', post)
        app.router.add_get('/v1/jobs/{id}', get)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, '127.0.0.1', 0)
        await site.start()
        port = site._server.sockets[0].getsockname()[1]
        try:
            with tempfile.TemporaryDirectory(dir=PROJECT / '.build') as directory:
                config = Path(directory) / 'operator.json'
                config.write_text(json.dumps({'endpoint': f'http://127.0.0.1:{port}', 'token': 'fixture-only'}))
                config.chmod(0o600)
                for ending in ('eof', 'signal', 'stop'):
                    with self.subTest(ending=ending):
                        fixture.calls.clear()
                        process = await asyncio.create_subprocess_exec(
                            str(PROJECT / 'scripts/ui-worker'), '--config', str(config),
                            '--device', 'fixture-device', '--app', 'Fixture', '--why-gui', 'Fixture only',
                            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                            stderr=asyncio.subprocess.PIPE)
                        try:
                            ready = json.loads(await asyncio.wait_for(process.stdout.readline(), 3))
                            self.assertEqual(ready['event'], 'ready')
                            process.stdin.write(b'{"id":1,"op":"observe","view":"identity","expect":[{"path":["app"],"equals":"Fixture"}]}\n')
                            await process.stdin.drain()
                            observed = json.loads(await asyncio.wait_for(process.stdout.readline(), 3))
                            self.assertTrue(observed['result']['ok'])
                            self.assertEqual(observed['result']['observation']['app'], 'Fixture')
                            self.assertNotIn('nodes', observed['result']['observation'])
                            if ending == 'eof':
                                process.stdin.close()
                            elif ending == 'signal':
                                process.terminate()
                            else:
                                process.stdin.write(b'{"id":"done","op":"stop"}\n')
                                await process.stdin.drain()
                            closed = json.loads(await asyncio.wait_for(process.stdout.readline(), 3))
                            self.assertEqual(closed['event'], 'closed')
                            self.assertTrue(closed['stop_confirmed'])
                            self.assertFalse(fixture.active)
                            self.assertEqual([c['op'] for c in fixture.calls].count('computer_start'), 1)
                            self.assertEqual([c['op'] for c in fixture.calls].count('computer_stop'), 1)
                            self.assertGreaterEqual(closed['host_elapsed_seconds'], ready['host_elapsed_seconds'])
                            await asyncio.wait_for(process.wait(), 3)
                            self.assertEqual((await process.stderr.read()).decode(), '')
                        finally:
                            if process.returncode is None:
                                process.kill()
                                await process.wait()
        finally:
            await runner.cleanup()


if __name__ == '__main__':
    unittest.main()

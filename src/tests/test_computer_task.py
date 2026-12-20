import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).parents[1] / 'cli'))
from computer_task import ComputerTask, VerificationMismatch, AuthorityLost, UncertainOutcome, require_text


class FakeClient:
    def __init__(self):
        self.active = False
        self.calls = []
        self.reject = None
        self.unknown = None
        self.chain_result = {"ok": True, "completed_steps": 2}

    async def job(self, device, payload):
        self.calls.append(dict(payload))
        op = payload['op']
        if self.unknown == op:
            return {'id': 'uncertain-1', 'state': 'outcome_unknown'}
        if self.reject == op:
            return {'state': 'failed', 'result': {'error': 'rejected'}}
        if op == 'computer_start':
            self.active = True
        if op == 'computer_stop':
            self.active = False
        if op == 'computer_run_steps':
            return {'state': 'completed', 'result': self.chain_result}
        if op == 'computer_status':
            result = {'active': self.active, 'session': 'same' if self.active else ''}
        elif op == 'computer_inspect':
            result = {'tree': {'title': 'fresh window'}}
        else:
            result = {'session': 'same'}
        return {'state': 'completed', 'result': result}


class ComputerTaskTests(unittest.IsolatedAsyncioTestCase):
    async def test_background_requires_explicit_executor_capability(self):
        client = FakeClient()
        with self.assertRaises(AuthorityLost):
            async with ComputerTask(client, 'device', 'fixture', 'background fixture', background=True):
                self.fail('Must refuse before starting an unsupported executor')
        self.assertNotIn('computer_start', [c['op'] for c in client.calls])

    async def test_capable_background_uses_same_scoped_lifecycle(self):
        class CapableClient(FakeClient):
            async def job(self, device, payload):
                result = await super().job(device, payload)
                if payload['op'] == 'computer_status':
                    result['result']['background_ref_input'] = True
                return result
        client = CapableClient()
        async with ComputerTask(client, 'device', 'fixture', 'background fixture', background=True):
            pass
        start = next(c for c in client.calls if c['op'] == 'computer_start')
        self.assertIs(start['background'], True)
        self.assertEqual([c['op'] for c in client.calls].count('computer_stop'), 1)

    async def test_exact_window_is_passed_only_at_session_binding(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'pid:123', 'fixture', window_id=456):
            pass
        self.assertEqual([c for c in client.calls if c['op'] == 'computer_start'][0]['window_id'], 456)
        self.assertTrue(all('window_id' not in c for c in client.calls if c['op'] != 'computer_start'))

    def test_invalid_window_ids_are_refused_before_remote_calls(self):
        for value in [True, False, 0, -1, 1.5, '123']:
            with self.assertRaises(ValueError):
                ComputerTask(FakeClient(), 'device', 'Fixture', 'fixture', window_id=value)

    async def test_chain_is_one_durable_job_in_existing_session(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            result = await task.run_steps([{'action': 'type', 'text': 'one'}, {'action': 'key', 'key': 'tab'}])
            self.assertTrue(result['ok'])
            self.assertEqual(client.calls[-1]['op'], 'computer_run_steps')
            self.assertEqual(client.calls[-1]['session'], task.session)
        self.assertEqual([p['op'] for p in client.calls].count('computer_run_steps'), 1)

    async def test_partial_chain_is_never_replayed(self):
        client = FakeClient()
        client.chain_result = {'ok': False, 'failed_index': 1, 'outcome_uncertain': True}
        with self.assertRaises(UncertainOutcome):
            async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
                await task.run_steps([{'action': 'type', 'text': 'one'}])
        self.assertEqual([p['op'] for p in client.calls].count('computer_run_steps'), 1)
        self.assertFalse(client.active)

    async def test_recoverable_phase_keeps_overlay_session_until_whole_task_finishes(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            async def mismatch(task):
                raise VerificationMismatch('filename was not replaced')
            phase = await task.phase('save', mismatch)
            self.assertFalse(phase.ok)
            self.assertTrue(client.active)
            self.assertEqual(task.state, 'recovering')
            self.assertNotIn('computer_stop', [c['op'] for c in client.calls])
            self.assertEqual(client.calls[-1]['op'], 'computer_think')
            self.assertEqual(client.calls[-1]['session'], 'same')
        self.assertEqual([c['op'] for c in client.calls].count('computer_stop'), 1)

    async def test_recovery_requires_fresh_observation_and_predicate_before_any_input(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            async def mismatch(task):
                raise VerificationMismatch('bad field')
            await task.phase('save', mismatch)
            with self.assertRaises(AuthorityLost):
                await task.action('type', text='unsafe')
            self.assertFalse(await task.recover(lambda snap: False))
            self.assertTrue(await task.recover(lambda snap: snap['tree']['title'] == 'fresh window'))
            await task.phase('correct', lambda task: task.action('type', text='correct'))
            self.assertEqual([c.get('text') for c in client.calls if c['op'] == 'computer_type'], ['correct'])

    async def test_owner_cancel_never_restarts_or_renews_authority(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            async def cancelled(task):
                client.active = False
                raise VerificationMismatch('local cancellation')
            with self.assertRaises(AuthorityLost):
                await task.phase('cancelled', cancelled)
            self.assertEqual(task.state, 'cancelled')
        self.assertEqual([c['op'] for c in client.calls].count('computer_start'), 1)
        self.assertNotIn('computer_think', [c['op'] for c in client.calls])

    async def test_uncertain_action_is_not_replayed_and_whole_task_stops(self):
        client = FakeClient()
        with self.assertRaises(UncertainOutcome):
            async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
                client.unknown = 'computer_click'
                await task.phase('click', lambda task: task.action('click', x=10, y=20))
        self.assertEqual([c['op'] for c in client.calls].count('computer_click'), 1)
        self.assertFalse(client.active)

    async def test_rejected_action_can_recover_without_input_replay(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            client.reject = 'computer_click'
            result = await task.phase('click', lambda task: task.action('click', ref='stale'))
            self.assertFalse(result.ok)
            self.assertTrue(client.active)
            self.assertEqual([c['op'] for c in client.calls].count('computer_click'), 1)

    async def test_existing_owner_is_not_replaced(self):
        client = FakeClient()
        client.active = True
        with self.assertRaises(AuthorityLost):
            async with ComputerTask(client, 'device', 'Fixture', 'GUI test'):
                pass
        self.assertNotIn('computer_start', [c['op'] for c in client.calls])

    async def test_actual_fatal_exit_stops_and_cannot_reopen(self):
        client = FakeClient()
        task = ComputerTask(client, 'device', 'Fixture', 'GUI test')
        with self.assertRaises(ValueError):
            async with task:
                raise ValueError('fatal bug')
        self.assertFalse(client.active)
        with self.assertRaises(RuntimeError):
            await task.__aenter__()

    def test_filename_prefix_is_not_accepted_as_the_requested_name(self):
        with self.assertRaises(VerificationMismatch):
            require_text('Безымянныйsmiley.png', 'smiley.png')
        with self.assertRaises(VerificationMismatch):
            require_text('smiley.png.png', 'smiley.png')

    def test_canonical_unicode_equivalence_is_accepted_without_changing_the_goal(self):
        require_text('Смаи\u0306лик.png', 'Смайлик.png')

    async def test_cleanup_network_failure_does_not_mask_the_original_error(self):
        client = FakeClient()
        original = client.job
        async def flaky(device, payload):
            if payload['op'] == 'computer_stop':
                raise TimeoutError('stop acknowledgement lost')
            return await original(device, payload)
        client.job = flaky
        task = ComputerTask(client, 'device', 'Fixture', 'GUI test')
        with self.assertRaisesRegex(ValueError, 'original failure'):
            async with task:
                raise ValueError('original failure')
        self.assertEqual(task.state, 'stop_unconfirmed')

    async def test_lifecycle_calls_are_not_available_to_phase_actions(self):
        client = FakeClient()
        async with ComputerTask(client, 'device', 'Fixture', 'GUI test') as task:
            with self.assertRaises(ValueError):
                await task.action('stop')


if __name__ == '__main__':
    unittest.main()

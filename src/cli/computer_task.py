"""One GUI task owner across short, recoverable phases.

Keep this context around the WHOLE worker loop, never around one tool/batch.
Native session checks remain authoritative; this wrapper never starts a second
session, retries an uncertain action, or resumes after local cancellation.
"""
from dataclasses import dataclass
import unicodedata


class VerificationMismatch(Exception):
    """An observed result differs from the expected result; re-observe/replan."""


def require_text(actual, expected):
    """Exact field verification; canonical Unicode equivalence is not a prefix match."""
    if not isinstance(actual, str) or unicodedata.normalize('NFC', actual) != unicodedata.normalize('NFC', expected):
        raise VerificationMismatch('Field content does not exactly match the intended value')


class ActionRejected(Exception):
    pass


class AuthorityLost(Exception):
    pass


class UncertainOutcome(Exception):
    pass


@dataclass(frozen=True)
class PhaseResult:
    ok: bool
    value: object = None
    error: str | None = None


class ComputerTask:
    OBSERVE = {'inspect', 'observe', 'cua_observe', 'screenshot', 'status'}
    ACTIONS = OBSERVE | {'move', 'click', 'drag', 'type', 'key', 'scroll', 'wait'}

    def __init__(self, client, device, app, reason, window_id=None, background=False):
        self.client, self.device, self.app, self.reason = client, device, app, reason
        if window_id is not None and (type(window_id) is not int or window_id <= 0):
            raise ValueError("window_id must be a positive integer")
        self.window_id = window_id
        if type(background) is not bool:
            raise ValueError("background must be boolean")
        self.background = background
        self.session = None
        self.state = 'new'
        self.phase_name = None

    async def _request(self, payload):
        job = await self.client.job(self.device, payload)
        if job['state'] == 'completed':
            return job.get('result', {})
        if job['state'] == 'failed':
            raise ActionRejected(str(job.get('result', {}).get('error', 'Action rejected')))
        raise UncertainOutcome(f"Job {job.get('id')} has state {job['state']}; inspect it, do not replay")

    async def __aenter__(self):
        if self.state != 'new':
            raise RuntimeError('A task cannot be reopened')
        current = await self._request({'op': 'computer_status'})
        if current.get('active'):
            raise AuthorityLost('Another GUI session is already active')
        if self.background and current.get('background_ref_input') is not True:
            raise AuthorityLost('Executor does not advertise background ref input')
        payload = {'op': 'computer_start', 'app': self.app,
                   'reason': self.reason, 'alternatives_checked': True}
        if self.window_id is not None:
            payload['window_id'] = self.window_id
        if self.background:
            payload['background'] = True
        result = await self._request(payload)
        self.session = result['session']
        self.state = 'thinking'
        return self

    async def action(self, op, **payload):
        if op not in self.ACTIONS:
            raise ValueError('Lifecycle operations belong to the task owner')
        if self.state not in ('thinking', 'acting', 'recovering'):
            raise AuthorityLost('The task has no active GUI authority')
        if self.state == 'recovering' and op not in self.OBSERVE:
            raise AuthorityLost('Re-observe and verify recovery before sending input')
        body = {'op': 'computer_'+op, **payload}
        if op != 'status':
            body['session'] = self.session
        return await self._request(body)

    async def run_steps(self, steps, timeout_seconds=30):
        """One durable native job, one session; never replay a partially run plan."""
        if self.state not in ('thinking', 'acting'):
            raise AuthorityLost('The task has no input authority')
        result = await self._request({'op': 'computer_run_steps', 'session': self.session,
                                      'steps': steps, 'timeout_seconds': timeout_seconds})
        if not result.get('ok'):
            message = f"Chain stopped at step {result.get('failed_index')}; inspect before continuing"
            if result.get('outcome_uncertain'):
                raise UncertainOutcome(message)
            raise ActionRejected(message)
        return result

    async def _hold_recovery(self):
        await self.check_authority()
        await self.think()
        self.state = 'recovering'

    async def check_authority(self):
        """Check native ownership without ever renewing/reacquiring a cancelled task."""
        if self.state not in ('thinking', 'acting', 'recovering'):
            raise AuthorityLost('The task has no active GUI authority')
        current = await self._request({'op': 'computer_status'})
        if not current.get('active') or current.get('session') != self.session:
            self.state = 'cancelled'
            raise AuthorityLost('The native session ended; automatic restart is forbidden')
        return current

    async def think(self, seconds=600):
        """Keep Thinking visible inside the same authority; never leave recovery."""
        if self.state not in ('thinking', 'acting', 'recovering'):
            raise AuthorityLost('The task has no active GUI authority')
        return await self._request({'op': 'computer_think', 'session': self.session,
                                    'seconds': seconds})

    async def phase(self, name, function):
        if self.state != 'thinking':
            raise AuthorityLost('A new phase requires an active or explicitly recovered task')
        self.state, self.phase_name = 'acting', name
        try:
            value = await function(self)
        except (VerificationMismatch, ActionRejected) as error:
            # A failed batch stops INPUT, not the surrounding GUI TASK. The same
            # session/overlay stays visible while the worker observes and replans.
            await self._hold_recovery()
            return PhaseResult(False, error=str(error))
        self.state = 'thinking'
        return PhaseResult(True, value=value)

    async def recover(self, predicate):
        if self.state != 'recovering':
            raise RuntimeError('Not in recovery')
        # Only a FRESH native observation can allow another input phase.
        snapshot = await self.action('inspect', app=self.app, limit=160)
        if not predicate(snapshot):
            return False
        self.state = 'thinking'
        return True

    async def __aexit__(self, kind, error, traceback):
        # This belongs to the whole execution loop, including failure/replanning,
        # not an individual batch. Genuine termination must hide the indicator.
        if self.session and self.state != 'cancelled':
            try:
                await self._request({'op': 'computer_stop', 'session': self.session})
            except Exception:
                self.state = 'stop_unconfirmed'
                if kind is None:
                    raise
                return False
        if self.state != 'cancelled':
            self.state = 'finished' if kind is None else 'failed'
        return False

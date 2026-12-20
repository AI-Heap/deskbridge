"""Opt-in fault injection for the authorized dev Mac and this project's own backend only."""
import asyncio
import base64
import importlib.util
import json
import os
from pathlib import Path
import shlex
import sys
import uuid
from aiohttp import ClientSession, ClientTimeout

ROOT=Path(__file__).parents[1]
spec=importlib.util.spec_from_file_location('agentctl',ROOT/'cli/agentctl.py')
cli=importlib.util.module_from_spec(spec);spec.loader.exec_module(cli)
SSH=['ssh','-F',os.path.expanduser('~/.ssh/@@lower@@_ilia_mac_temp_config'),'-o','BatchMode=yes','ilia-mac-temp']

async def command(argv, check=True):
    p=await asyncio.create_subprocess_exec(*argv,stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.PIPE)
    out,err=await p.communicate()
    if check and p.returncode: raise RuntimeError(f'Command failed ({p.returncode}): {err.decode()[:300]}')
    return p.returncode,out.decode(),err.decode()

async def main():
    config=json.loads(Path(os.environ.get('@@upper@@_OPERATOR_CONFIG',os.path.expanduser('~/.config/@@lower@@-agent/operator.json'))).read_text())
    device=os.environ['@@upper@@_DEVICE_ID'];workspace=config['workspace']
    q=shlex.quote
    evidence=ROOT/'.build/live-test';evidence.mkdir(parents=True,exist_ok=True)
    processes=[];results=[]
    log=open(evidence/'recovery-client.log','ab')
    pidfile=workspace+'/.build/recovery-client.pid'
    binary=workspace+'/dist/@@name@@.app/Contents/MacOS/@@stem@@Agent'
    async def start(cfg='device.json'):
        script=f'cd {q(workspace)}\necho $$ > {q(pidfile)}\nexec {q(binary)} --headless --config {q(workspace+"/config/"+cfg)}'
        p=await asyncio.create_subprocess_exec(*SSH,script,stdout=log,stderr=log)
        processes.append(p)
        await asyncio.sleep(.3)
        return p
    async def stop(sig='TERM'):
        # PID file was written by our exact SSH exec above; no process-name scanning.
        await command(SSH+[f'kill -{sig} "$(cat {q(pidfile)})"'],check=False)
        await asyncio.sleep(.3)
    async def flag(path):
        for _ in range(50):
            rc,_,_=await command(SSH+[f'test -f {q(path)}'],check=False)
            if rc==0:return
            await asyncio.sleep(.1)
        raise AssertionError('Command did not start')
    def ok(name):
        results.append({'check':name,'passed':True});print('PASS',name,flush=True)
        (evidence/'recovery-results.json').write_text(json.dumps(results,indent=2))
    try:
        async with ClientSession(timeout=ClientTimeout(total=180)) as session:
            c=cli.Client(config,session)
            async def online(transport):
                for _ in range(180):
                    try:
                        ds=await c.request('GET','/v1/devices')
                        if any(d['id']==device and d['online'] and d['transport']==transport for d in ds): return
                    except Exception: pass
                    await asyncio.sleep(.5)
                raise AssertionError('Client did not reconnect with '+transport)
            await start();await online('wss')
            # A second instance must not replace the connected client or touch its journal.
            rc,out,err=await command(SSH+[f'{q(binary)} --headless --config {q(workspace+"/config/device.json")}'],check=False)
            assert rc!=0 and 'экземпляр' in err,(rc,out,err)
            ok('second client instance refused by per-device file lock')
            # Restart backend while one tracked, harmless command finishes offline.
            prefix=workspace+'/.build/live-test/offline-'+uuid.uuid4().hex
            payload={'op':'exec','argv':['/bin/sh','-c',f'printf started > {q(prefix)}; sleep 2; printf done >> {q(prefix)}; printf offline-result'],'cwd':workspace,'timeout':20}
            job=await c.job(device,payload,wait=0);await flag(prefix)
            await command(['systemctl','--user','stop','@@lower@@-agent-backend.service'])
            await asyncio.sleep(3)
            await command(['systemctl','--user','start','@@lower@@-agent-backend.service'])
            result=await c.job(device,payload,job['id'],wait=120)
            assert result['state']=='completed' and result['result']['stdout']=='offline-result',result
            content=await c.value(device,{'op':'file_read','path':prefix})
            assert base64.b64decode(content['data'])==b'starteddone'
            ok('backend outage: job finishes locally, result survives and replays without re-execution')
            await stop()
            # Forced polling additionally proves HTTP-only operation independently of WSS.
            rc,_,_=await command(SSH+[f'/usr/bin/python3 -c '+q('import json,pathlib; p=pathlib.Path('+repr(workspace+'/config/device.json')+'); c=json.loads(p.read_text()); c["preferred_transport"]="poll"; o=p.with_name("poll-test.json"); o.write_text(json.dumps(c)); o.chmod(0o600)')])
            await start('poll-test.json');await online('poll')
            r=await c.value(device,{'op':'info'});assert r['version']=='0.1.0'
            r=await c.value(device,{'op':'exec','argv':['/bin/echo','https-only-ok'],'cwd':workspace,'timeout':10})
            assert r['stdout']=='https-only-ok\n'
            ok('HTTPS long-polling delivers commands and returns results without WebSocket')
            await stop();await start();await online('wss')
            # Crash after durable start: shell may finish, but that command must never be launched again.
            prefix=workspace+'/.build/live-test/crash-'+uuid.uuid4().hex
            payload={'op':'exec','argv':['/bin/sh','-c',f'printf started > {q(prefix)}; sleep 3; printf done >> {q(prefix)}'],'cwd':workspace,'timeout':20}
            job=await c.job(device,payload,wait=0);await flag(prefix)
            await stop('KILL');await asyncio.sleep(4)
            await start();await online('wss')
            result=await c.job(device,payload,job['id'],wait=60)
            assert result['state']=='outcome_unknown',result
            content=await c.value(device,{'op':'file_read','path':prefix})
            assert base64.b64decode(content['data'])==b'starteddone'
            ok('client crash: unknown outcome reported, no unsafe automatic retry')
            await stop()
            # Headless tests end disconnected; the owner can launch the app normally.
    finally:
        await command(['systemctl','--user','start','@@lower@@-agent-backend.service'],check=False)
        await stop()
        for p in processes:
            try: await asyncio.wait_for(p.wait(),3)
            except asyncio.TimeoutError: p.terminate();await p.wait()
        log.close()
    print(json.dumps({'passed':len(results),'checks':results},indent=2))

if __name__=='__main__':asyncio.run(main())

"""Opt-in live test. Only touches synthetic files under the configured workspace/.build/live-test."""
import asyncio
import base64
import importlib.util
import json
import os
from pathlib import Path
import secrets
import plistlib
import sys
import time
import uuid
from aiohttp import ClientSession, ClientTimeout

spec = importlib.util.spec_from_file_location('agentctl', Path(__file__).parents[1]/'cli/agentctl.py')
cli = importlib.util.module_from_spec(spec); spec.loader.exec_module(cli)

async def main():
    root = Path(__file__).parents[1]
    config = json.loads(Path(os.environ.get('@@upper@@_OPERATOR_CONFIG', os.path.expanduser('~/.config/@@lower@@-agent/operator.json'))).read_text())
    device = os.environ['@@upper@@_DEVICE_ID']
    local = root/'.build/live-test'; local.mkdir(parents=True,exist_ok=True)
    remote = config['workspace']+'/.build/live-test'
    results = []
    def ok(name):
        results.append({'check':name,'passed':True}); print('PASS',name,flush=True)
        (local/'results.json').write_text(json.dumps(results,indent=2))
    async with ClientSession(timeout=ClientTimeout(total=180)) as s:
        c = cli.Client(config,s)
        async def execute(argv, timeout=60, id=None):
            r = await c.job(device,{'op':'exec','argv':argv,'cwd':config['workspace'],'timeout':timeout},id,wait=120)
            assert r['state']=='completed',r
            return r['result']
        info = await c.value(device,{'op':'info'})
        assert info['version']==plistlib.loads((root/'client/Info.plist').read_bytes())['CFBundleShortVersionString']; ok('native Swift client info over authenticated TLS')
        r = await execute(['/bin/mkdir','-p',remote]); assert r['exit_code']==0
        r = await execute(['/bin/sh','-c','printf stdout-ok; printf stderr-ok >&2; exit 7'])
        assert r['stdout']=='stdout-ok' and r['stderr']=='stderr-ok' and r['exit_code']==7,r
        ok('command stdout, stderr and exit status')
        marker = remote+'/once-'+uuid.uuid4().hex
        payload = ['/bin/sh','-c',f'printf x >> {marker}']
        request_id=uuid.uuid4().hex
        await execute(payload,id=request_id); await execute(payload,id=request_id)
        content=await c.value(device,{'op':'file_read','path':marker})
        assert base64.b64decode(content['data'])==b'x'
        ok('same request ID executes exactly once within a known journal outcome')
        src=local/'payload.bin'; src.write_bytes(secrets.token_bytes(700123))
        dst=remote+'/payload-'+uuid.uuid4().hex+'.bin'
        up=await c.upload(device,str(src),dst)
        out=local/('download-'+uuid.uuid4().hex+'.bin')
        down=await c.download(device,dst,str(out))
        assert out.read_bytes()==src.read_bytes() and up['sha256']==down['sha256']
        ok('chunked upload and download, SHA-256 verified')
        resume_dst=remote+'/resume-'+uuid.uuid4().hex+'.bin'
        await c.value(device,{'op':'file_write','path':resume_dst,'mode':'create','offset':0,'data':base64.b64encode(src.read_bytes()[:123456]).decode()})
        resumed=await c.upload(device,str(src),resume_dst,resume=True)
        assert resumed['sha256']==up['sha256']
        partial=local/('partial-'+uuid.uuid4().hex+'.bin'); partial.write_bytes(src.read_bytes()[:234567])
        await c.download(device,dst,str(partial),resume=True)
        assert partial.read_bytes()==src.read_bytes()
        ok('upload and download resume from an interrupted chunk boundary')
        r=await c.job(device,{'op':'file_read','path':'/tmp/@@lower@@-agent-outside-workspace-fixture'})
        assert r['state']=='failed',r
        ok('file access outside configured roots rejected')
        start=time.monotonic(); r=await execute(['/bin/sleep','10'],timeout=1)
        assert r['exit_code']!=0 and time.monotonic()-start < 8,r
        ok('execution timeout terminates the direct child')
        rs=await asyncio.gather(*[execute(['/bin/echo',str(i)]) for i in range(6)])
        assert [r['stdout'].strip() for r in rs]==[str(i) for i in range(6)]
        ok('six concurrent jobs queued beyond client concurrency limit')
        # Echo fixture binds only a temporary loopback port and runs as one tracked job.
        port_file=remote+'/echo-port-'+uuid.uuid4().hex
        script='''import socket,pathlib
s=socket.socket();s.bind(('127.0.0.1',0));s.listen(1);s.settimeout(30)
pathlib.Path(PORTFILE).write_text(str(s.getsockname()[1]))
c,_=s.accept();c.settimeout(10)
while True:
 d=c.recv(32768)
 if not d:break
 c.sendall(d)
c.close();s.close()
'''.replace('PORTFILE',repr(port_file))
        echo_job=await c.job(device,{'op':'exec','argv':['/usr/bin/python3','-c',script],'cwd':config['workspace'],'timeout':45},wait=0)
        for _ in range(30):
            p=await c.job(device,{'op':'file_read','path':port_file},wait=10)
            if p['state']=='completed': break
            await asyncio.sleep(.25)
        assert p['state']=='completed',p
        port=int(base64.b64decode(p['result']['data']))
        ws=await c.stream(device,'tcp',host='127.0.0.1',port=str(port))
        hello=await ws.receive_json(timeout=15);assert hello['type']=='stream_opened',hello
        data=secrets.token_bytes(12345)
        await ws.send_json({'type':'stream_data','data':base64.b64encode(data).decode()})
        received=b''
        while len(received)<len(data):
            msg=await ws.receive_json(timeout=10);assert msg['type']=='stream_data',msg
            received+=base64.b64decode(msg['data'])
        assert received==data
        await ws.close()
        ok('multiplexed TCP tunnel round-trip through WSS')
        ws=await c.stream(device,'tcp',host='192.0.2.1',port='22')
        m=await ws.receive_json(timeout=15);assert m['type']=='stream_error',m
        await ws.close();ok('tunnel host allowlist enforced')
        ws=await c.stream(device,'pty',cwd=config['workspace'])
        hello=await ws.receive_json(timeout=15);assert hello['type']=='stream_opened',hello
        await ws.send_json({'type':'stream_data','data':base64.b64encode(b'printf "PTY-%s\\n" OK\nexit\n').decode()})
        output=b''
        for _ in range(20):
            msg=await ws.receive_json(timeout=10)
            if msg['type']!='stream_data':break
            output+=base64.b64decode(msg['data'])
            if b'PTY-OK' in output:break
        assert b'PTY-OK' in output,repr(output)
        await ws.close();ok('interactive controlling PTY shell executes input')
    print(json.dumps({'passed':len(results),'checks':results},indent=2))

if __name__=='__main__':asyncio.run(main())

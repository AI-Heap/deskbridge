"""Scoped same-host relay authentication; never exports a key to a device."""
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import stat
import time
from aiohttp import WSMsgType

ORDER=('keyId','instanceId','sessionId','clientNonce','serverNonce','issuedAtMs','expiresAtMs','role','transport','method','resource','flow')
def encode(data):return base64.urlsafe_b64encode(data).decode().rstrip('=')
def key_id(key):return encode(hashlib.sha256(key).digest())[:22]
def proof(key,kind,fields,client=None):
    values=['openclaw.browser-relay.auth',2,kind]+[fields[k] for k in ORDER]
    if kind=='accept':values.append(client)
    return encode(hmac.new(key,json.dumps(values,separators=(',',':'),ensure_ascii=False).encode(),hashlib.sha256).digest())
def read_private_relay_key(path=None):
    path=Path(path) if path else Path.home()/'.openclaw/credentials/browser-extension-relay.secret'
    before=path.lstat()
    if not stat.S_ISREG(before.st_mode) or before.st_uid!=os.getuid() or before.st_nlink!=1 or before.st_mode&0o077 or before.st_size>128:
        raise ValueError('Private relay key permissions invalid')
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    try:
        current=os.fstat(fd)
        if (current.st_dev,current.st_ino)!=(before.st_dev,before.st_ino) or current.st_uid!=os.getuid() or current.st_nlink!=1 or current.st_mode&0o077:raise ValueError('Relay key changed')
        raw=os.read(fd,128).strip()
        after=path.lstat()
        if (after.st_dev,after.st_ino)!=(before.st_dev,before.st_ino) or after.st_uid!=os.getuid() or after.st_nlink!=1 or after.st_mode&0o077 or not re.fullmatch(b'[0-9a-f]{64}',raw):raise ValueError('Relay key invalid')
        return bytes.fromhex(raw.decode())
    finally:os.close(fd)

async def authenticate(ws,key):
    nonce=encode(secrets.token_bytes(32))
    await ws.send_json({'type':'auth.hello','v':2,'keyId':key_id(key),'clientNonce':nonce})
    frame=await ws.receive()
    if frame.type!=WSMsgType.TEXT:raise ValueError('Relay authentication frame refused')
    fields=json.loads(frame.data);now=int(time.time()*1000)
    expected={'type','v','serverProof',*ORDER}
    if set(fields)!=expected or fields['type']!='auth.challenge' or fields['v']!=2 or fields['keyId']!=key_id(key) or fields['clientNonce']!=nonce:
        raise ValueError('Relay challenge mismatch')
    if any(fields[k]!=v for k,v in {'role':'extension','transport':'websocket','method':'GET','resource':'/extension','flow':'extension'}.items()):
        raise ValueError('Relay challenge binding mismatch')
    if type(fields['issuedAtMs']) is not int or type(fields['expiresAtMs']) is not int or not now-30000<=fields['issuedAtMs']<=now+2000 or not now<=fields['expiresAtMs']<=now+30000:
        raise ValueError('Relay challenge expired')
    if not hmac.compare_digest(fields['serverProof'],proof(key,'server',fields)):raise ValueError('Relay server proof invalid')
    client=proof(key,'client',fields)
    await ws.send_json({'type':'auth.response','v':2,'sessionId':fields['sessionId'],'clientProof':client})
    frame=await ws.receive()
    if frame.type!=WSMsgType.TEXT:raise ValueError('Relay acceptance frame refused')
    accepted=json.loads(frame.data)
    if set(accepted)!={'type','v','sessionId','acceptProof'} or accepted['type']!='auth.ok' or accepted['v']!=2 or accepted['sessionId']!=fields['sessionId'] or not hmac.compare_digest(accepted['acceptProof'],proof(key,'accept',fields,client)):
        raise ValueError('Relay acceptance proof invalid')

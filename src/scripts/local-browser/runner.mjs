import {createRequire} from 'node:module';
import {open} from 'node:fs/promises';
import {constants} from 'node:fs';
import http from 'node:http';
import {createRelayHandshake,parseFlatJSON,challengePath,completePath} from './relay-v2.mjs';
import {createLocalCdpAdapter} from './cdp-adapter.mjs';
import {runPublicGoal,validatePlan,describeGoalFailure} from './goal.mjs';

const abort=new AbortController(); let adapter, browser, limit;
for(const name of ['SIGTERM','SIGINT'])process.once(name,()=>{abort.abort();void adapter?.close();});
const output=value=>process.stdout.write(JSON.stringify(value)+'\n');
async function readKey(path) {
  const file=await open(path,constants.O_RDONLY|constants.O_NOFOLLOW);
  try {const stat=await file.stat();if(!stat.isFile()||stat.uid!==process.getuid()||stat.nlink!==1||(stat.mode&0o077)!==0||stat.size>128)throw new Error('private_key_required');
    const key=(await file.readFile('utf8')).trim();if(!/^[0-9a-f]{64}$/.test(key))throw new Error('private_key_invalid');return key;
  }finally{await file.close();}
}
async function probe(relayURL,key) {
  if(!/^http:\/\/127\.0\.0\.1:[1-9][0-9]*$/.test(relayURL))throw new Error('invalid_relay');
  const url=new URL(relayURL),agent=new http.Agent({keepAlive:true,maxSockets:1}),auth=createRelayHandshake(key);
  let socket;const connect=agent.createConnection.bind(agent);
  agent.createConnection=(opts,cb)=>{if(socket){cb(new Error('binding_changed'));return;}socket=connect(opts,cb);return socket;};
  const request=(path,body)=>new Promise((resolve,reject)=>{
    const text=JSON.stringify(body);const req=http.request({hostname:'127.0.0.1',port:url.port,path,method:'POST',agent,signal:abort.signal,
      headers:{'Content-Type':'application/json','Content-Length':Buffer.byteLength(text)}},res=>{
      if(res.statusCode!==200||res.socket!==socket){req.destroy(new Error('relay_probe_rejected'));return;}
      let text='';res.on('data',chunk=>{text+=chunk;if(text.length>16384)req.destroy(new Error('relay_probe_limit'));});
      res.on('error',reject);res.on('end',()=>{try{resolve(parseFlatJSON(text));}catch{reject(new Error('relay_probe_invalid'));}});
    });req.setTimeout(2000,()=>req.destroy(new Error('relay_probe_timeout')));req.on('error',reject);req.end(text);
  });
  try{auth.accept(await request(completePath,auth.respond(await request(challengePath,auth.hello))));}
  finally{agent.destroy();auth.dispose();}
}
try {
  let raw='';for await(const chunk of process.stdin){raw+=chunk;if(raw.length>16384)throw new Error('plan_limit');}
  const input=JSON.parse(raw),key=await readKey(input.keyPath);abort.signal.throwIfAborted();
  if(process.argv[2]==='--probe'){
    limit=setTimeout(()=>abort.abort(),5000);
    // Readiness probes contain no CDP/actions. Retry ONLY connection refusal
    // during startup, never a rejected authentication or uncertain command.
    for(;;){try{await probe(input.relayURL,key);break;}catch(error){
      abort.signal.throwIfAborted();if(error.code!=='ECONNREFUSED')throw error;
      await new Promise(resolve=>setTimeout(resolve,150));
    }}
    output({ok:true,relayAuthenticated:true});
  }
  else {
    const plan=validatePlan(input.plan);limit=setTimeout(()=>{abort.abort();void adapter?.close();},plan.timeoutMs);
    const require=createRequire(`${process.argv[2]}/package.json`);
    const {WebSocket,WebSocketServer}=require(`${process.argv[2]}/node_modules/ws/index.js`),{chromium}=require('playwright-core');
    adapter=await createLocalCdpAdapter({relayURL:input.relayURL,scopedRelayKey:key,WebSocket,WebSocketServer,signal:abort.signal,lifetimeMs:plan.timeoutMs});
    browser=await chromium.connectOverCDP(adapter.endpointURL,{headers:adapter.headers,timeout:10000});
    const result=await runPublicGoal({browser,plan,signal:abort.signal,closeTransport:()=>{abort.abort();void adapter.close();},progress:value=>output({progress:value})});
    output(result);
  }
} catch(error) {
  // No URL, page text, keys or Playwright call-log dumps in durable native results.
  output(describeGoalFailure(error,abort.signal.aborted));process.exitCode=1;
} finally {clearTimeout(limit);await adapter?.close();}

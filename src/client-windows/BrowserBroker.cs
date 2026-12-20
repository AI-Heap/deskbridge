using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.IO.Pipes;
using System.Collections.Generic;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Windows.Forms;

namespace @@stem@@Windows {
public sealed class BrowserBroker : IDisposable {
    sealed class Peer {
        public string Id=Guid.NewGuid().ToString(),Instance="",Version="";public BrowserParent Parent;public NamedPipeServerStream Pipe;public DateTime Seen=DateTime.UtcNow;
        public volatile bool Closed;public bool Multi;public int Queued;public Task Tail=Task.FromResult(0);
        public void Close(){Closed=true;try{Pipe.Dispose();}catch{}}
        public void Send(Dictionary<string,object> value,Action failed){
            int bytes=Encoding.UTF8.GetByteCount(J.Text(value));if(Interlocked.Add(ref Queued,bytes)>2000000){Interlocked.Add(ref Queued,-bytes);Close();failed();return;}
            Tail=Write(value,bytes,Tail,failed);
        }
        async Task Write(Dictionary<string,object> value,int bytes,Task previous,Action failed){try{await previous;if(Closed)return;await BrowserWire.Write(Pipe,value);}catch{Close();failed();}finally{Interlocked.Add(ref Queued,-bytes);}}
    }
    sealed class Pending {public string Peer,Session;public TaskCompletionSource<Dictionary<string,object>> Done=new TaskCompletionSource<Dictionary<string,object>>();}
    readonly Action<Action> post;readonly Func<Func<Task<Dictionary<string,object>>>,Task<Dictionary<string,object>>> ui;
    readonly Desktop desktop;readonly Transport transport;readonly Store store;readonly string ownHash;
    readonly Dictionary<string,Peer> peers=new Dictionary<string,Peer>();readonly Dictionary<string,Pending> pending=new Dictionary<string,Pending>();
    readonly System.Windows.Forms.Timer timer=new System.Windows.Forms.Timer {Interval=15000};
    readonly object gate=new object();NamedPipeServerStream listener;volatile bool stopped,running;
    readonly BrowserSessionPool sessions;public Action Changed;int refusals,dispatched;
    public int ActiveCount {get{return sessions.Count;}}
    public BrowserBroker(Action<Action> post,Func<Func<Task<Dictionary<string,object>>>,Task<Dictionary<string,object>>> ui,Desktop desktop,Transport transport,Store store){
        this.post=post;this.ui=ui;this.desktop=desktop;this.transport=transport;this.store=store;ownHash=J.Hash(File.ReadAllBytes(BrowserIdentity.OwnImage));
        sessions=new BrowserSessionPool(lease=>desktop.ValidateBrowserTarget((BrowserParent)lease.Target,lease.Epoch),Revoke);timer.Tick+=(s,e)=>Heartbeat();timer.Start();Task.Run(()=>Listen());
    }
    Task<Dictionary<string,object>> OnUI(Func<Dictionary<string,object>> action){return ui(()=>Task.FromResult(action()));}
    static Dictionary<string,object> Unknown(string error){return J.Obj("ok",false,"unknownOutcome",true,"cleanupComplete",false,"error",error);}
    async Task Listen(){
        while(!stopped){NamedPipeServerStream pipe=null;bool retry=false;
            try{
                var acl=new PipeSecurity();acl.SetAccessRuleProtection(true,false);acl.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User,PipeAccessRights.FullControl,AccessControlType.Allow));
                pipe=new NamedPipeServerStream(BrowserWire.PipeName,PipeDirection.InOut,8,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,65536,65536,acl);
                lock(gate){if(stopped){pipe.Dispose();return;}listener=pipe;running=true;}
                await pipe.WaitForConnectionAsync();lock(gate){if(Object.ReferenceEquals(listener,pipe))listener=null;}
                if(stopped){pipe.Dispose();return;}ReadPeer(pipe);pipe=null;
            }catch{if(pipe!=null)pipe.Dispose();retry=true;}
            if(retry&&!stopped)await Task.Delay(500);
        }
    }
    async void ReadPeer(NamedPipeServerStream pipe){
        var peer=new Peer {Pipe=pipe};
        try{
            int pid=BrowserWire.ClientPid(pipe);BrowserIdentity.SameApp(pid,ownHash);peer.Parent=BrowserIdentity.Parent(pid);
            var first=BrowserWire.Read(pipe);if(await Task.WhenAny(first,Task.Delay(3000))!=first)throw new IOException("native_hello_timeout");var hello=await first;
            if(J.S(hello,"type")!="native"||J.S(hello,"origin")!=BrowserWire.Origin||J.S(hello,"browser")!=peer.Parent.Browser)throw new OperationRefused("native_hello");
            await OnUI(()=>{if(stopped||peers.Count>=8)throw new OperationRefused("native_peer_capacity");peers.Add(peer.Id,peer);return J.Obj();});
            while(!stopped&&!peer.Closed){var value=await BrowserWire.Read(pipe);await OnUI(()=>{Receive(peer,value);return J.Obj();});}
        }catch(Exception e){bool refused=!peer.Closed&&!stopped&&!(e is EndOfStreamException);post(()=>{if(refused)refusals++;Remove(peer.Id);});}finally{peer.Close();post(()=>Remove(peer.Id));}
    }
    void Send(Peer peer,Dictionary<string,object> value){peer.Send(value,()=>post(()=>Remove(peer.Id)));}
    void Receive(Peer peer,Dictionary<string,object> value){
        if(peer.Closed||!peers.ContainsKey(peer.Id))return;peer.Seen=DateTime.UtcNow;string type=J.S(value,"type");
        if(type=="hello"){
            Guid instance;if(peer.Instance!=""||!Guid.TryParse(J.S(value,"instance"),out instance)||J.S(value,"version")!="1.0.0"||peers.Values.Any(p=>p.Id!=peer.Id&&p.Parent.Browser==peer.Parent.Browser&&p.Instance==instance.ToString()))throw new OperationRefused("extension_identity_or_version");
            object rawCaps;var caps=value.TryGetValue("capabilities",out rawCaps)?rawCaps as System.Collections.IEnumerable:null;
            peer.Multi=caps!=null&&caps.Cast<object>().Any(x=>x is string&&(string)x=="sessions-v1");
            peer.Instance=instance.ToString();peer.Version="1.0.0";Send(peer,J.Obj("v",1,"type","welcome","browser",peer.Parent.Browser,"connection",peer.Id,"capabilities",new[]{"sessions-v1"}));return;
        }
        if(peer.Instance=="")throw new OperationRefused("extension_hello_required");
        if(type=="stop"){string id=J.S(value,"session");if(id=="")sessions.StopConnection(peer.Id);else{var item=sessions.All.FirstOrDefault(x=>x.Id==id&&x.Connection==peer.Id);if(item!=null)sessions.End(id);}return;}
        if(type=="pong"||type=="progress")return;
        if(type=="result"){
            string id=J.S(value,"id");Pending item;var result=value.ContainsKey("result")?value["result"] as Dictionary<string,object>:null;
            if(result!=null&&pending.TryGetValue(id,out item)&&item.Peer==peer.Id&&(!peer.Multi||J.S(value,"session")==item.Session)){pending.Remove(id);item.Done.TrySetResult(result);}return;
        }
        throw new OperationRefused("extension_message");
    }
    void Heartbeat(){sessions.Expire();foreach(var peer in peers.Values.ToArray())if((DateTime.UtcNow-peer.Seen).TotalSeconds>45)Remove(peer.Id);else Send(peer,J.Obj("v",1,"type","ping"));}
    void Remove(string id){
        Peer peer;if(peers.TryGetValue(id,out peer)){peers.Remove(id);peer.Close();}
        foreach(var request in pending.Where(x=>x.Value.Peer==id).ToArray()){pending.Remove(request.Key);request.Value.Done.TrySetResult(Unknown("browser_disconnected"));}
        sessions.StopConnection(id);
    }
    void UpdateSessions(){desktop.BrowserSessionCount=sessions.Count;if(Changed!=null)Changed();}
    void Revoke(BrowserSessionLease lease){
        foreach(var request in pending.Where(x=>x.Value.Session==lease.Id).ToArray()){pending.Remove(request.Key);request.Value.Done.TrySetResult(Unknown("authority_ended"));}
        Peer peer;if(peers.TryGetValue(lease.Connection,out peer)){
            if(peer.Multi)Send(peer,J.Obj("v",1,"type","revoke","session",lease.Id));else Remove(peer.Id);
        }
        UpdateSessions();
    }
    public void StopAll(){sessions.StopAll();}
    public void Dispose(){stopped=true;running=false;timer.Stop();timer.Dispose();StopAll();foreach(string id in peers.Keys.ToArray())Remove(id);lock(gate){if(listener!=null)listener.Dispose();listener=null;}}
    Peer Selected(Dictionary<string,object> p){Peer peer;if(!peers.TryGetValue(J.S(p,"connection"),out peer)||peer.Closed||peer.Instance=="")throw new OperationRefused("explicit_connected_profile_required");return peer;}
    async Task<Dictionary<string,object>> Request(Peer peer,BrowserSessionLease lease,Dictionary<string,object> command,int milliseconds){
        string id=Guid.NewGuid().ToString();var item=new Pending {Peer=peer.Id,Session=lease.Id};pending.Add(id,item);
        var message=new Dictionary<string,object>(command);message["v"]=1;message["type"]="command";message["id"]=id;
        // Caller cannot substitute another session in the command body.
        message.Remove("session");if(peer.Multi)message["session"]=lease.Id;dispatched++;Send(peer,message);
        if(await Task.WhenAny(item.Done.Task,Task.Delay(milliseconds))!=item.Done.Task){
            pending.Remove(id);if(peer.Multi)Send(peer,J.Obj("v",1,"type","cancel","id",id,"session",lease.Id));sessions.End(lease.Id);return Unknown("cancelled_or_timeout");
        }
        return await item.Done.Task;
    }
    public Task<Dictionary<string,object>> Execute(Dictionary<string,object> p,int epoch){return ui(()=>ExecuteUI(p,epoch));}
    public Dictionary<string,object> Snapshot(){return J.Obj("running",running,"connections",peers.Values.Where(x=>x.Instance!=""&&!x.Closed).Select(x=>J.Obj("connection",x.Id,"browser",x.Parent.Browser,"instance",x.Instance,"extensionVersion",x.Version,"parallelSessions",x.Multi)).ToArray(),"goalRunning",sessions.All.Any(x=>x.Goal),"session",sessions.Count==1?sessions.All[0].Id:"","sessions",sessions.All.Select(x=>J.Obj("session",x.Id,"connection",x.Connection,"busy",x.Busy,"goal",x.Goal)).ToArray(),"maxSessions",BrowserSessionPool.Capacity,"refusals",refusals,"nativeClients",peers.Count,"expectedExtensionVersion","1.0.0","commandsDispatched",dispatched);}
    public Dictionary<string,object> SetupLocal(string browser){if(stopped||transport.Maintenance||desktop.Active||sessions.Count>0||pending.Count>0)throw new OperationRefused("browser_setup_busy");return BrowserRegistration.Setup(browser,store);}
    BrowserSessionLease Open(Peer peer,int epoch){var lease=sessions.Open(peer.Id,epoch,peer.Multi,peer.Parent);UpdateSessions();return lease;}
    async Task<Dictionary<string,object>> ExecuteUI(Dictionary<string,object> p,int epoch){
        if(stopped||!transport.IsCurrent(epoch))throw new OperationRefused("browser_connection_retired");string op=J.S(p,"op");
        if(op=="browser_extension_status")return Snapshot();
        if(op=="browser_local_setup")return SetupLocal(J.S(p,"browser"));
        if(op=="browser_extension_end"){
            var lease=sessions.All.FirstOrDefault(x=>x.Id==J.S(p,"session"));if(lease==null)throw new OperationRefused("browser_session_mismatch");
            sessions.Get(lease.Id,lease.Connection,epoch);sessions.End(lease.Id);return J.Obj("stopped",true,"session",lease.Id);
        }
        var peer=Selected(p);
        if(op=="browser_extension_start"){
            var lease=Open(peer,epoch);return J.Obj("session",lease.Id,"connection",peer.Id,"browser",peer.Parent.Browser,"parallelSessions",peer.Multi);
        }
        if(op=="browser_extension_command"){
            var lease=sessions.Get(J.S(p,"session"),peer.Id,epoch);var command=p.ContainsKey("command")?p["command"] as Dictionary<string,object>:null;
            if(command==null||!new[]{"tabs","createTab","closeTab","attach","detach","cdp"}.Contains(J.S(command,"op"))||Encoding.UTF8.GetByteCount(J.Text(command))>16000)throw new OperationRefused("browser_command");
            sessions.Begin(lease,false);
            try{var result=await Request(peer,lease,command,12000);try{sessions.Get(lease.Id,peer.Id,epoch);}catch{return Unknown("authority_ended");}if(J.B(result,"unknownOutcome"))sessions.End(lease.Id);return result;}
            finally{sessions.Complete(lease);}
        }
        if(op=="browser_extension_goal"){
            var plan=p.ContainsKey("plan")?p["plan"] as Dictionary<string,object>:null;
            if(plan==null||Encoding.UTF8.GetByteCount(J.Text(plan))>12000)throw new OperationRefused("browser_plan");double timeout=ProtocolValue.Number(plan,"timeoutMs",1000,120000);if(timeout!=Math.Floor(timeout))throw new OperationRefused("browser_timeout");
            var lease=Open(peer,epoch);sessions.Begin(lease,true);
            try{var result=await Request(peer,lease,J.Obj("op","goal","plan",plan),(int)timeout+2000);try{sessions.Get(lease.Id,peer.Id,epoch);}catch{return Unknown("authority_ended");}if(J.B(result,"unknownOutcome"))sessions.End(lease.Id);return result;}
            finally{sessions.Complete(lease);sessions.End(lease.Id);}
        }
        throw new OperationRefused("unsupported_windows_browser_operation");
    }
}
}

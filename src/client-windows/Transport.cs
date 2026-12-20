using System;
using System.IO;
using System.Text;
using System.Net;
using System.Net.WebSockets;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;

namespace @@stem@@Windows {
public sealed class Transport : IDisposable {
    readonly Config config;readonly Journal journal;readonly CancellationTokenSource lifetime=new CancellationTokenSource();
    readonly SemaphoreSlim writer=new SemaphoreSlim(1,1);readonly HashSet<string> running=new HashSet<string>();
    public Func<Dictionary<string,object>,int,Task<Dictionary<string,object>>> Execute;
    public Action<Dictionary<string,object>,int> Event;public Action Disconnected;public Action<string> Status;
    ClientWebSocket socket;int generation;
    bool maintenance;volatile bool confirmed,updating;
    public Transport(Config config,Store store){this.config=config;journal=new Journal(store);}
    public bool Connected {get{var current=socket;return confirmed&&current!=null&&current.State==WebSocketState.Open;}}
    public int Generation {get{return Volatile.Read(ref generation);}}
    public bool IsCurrent(int expected){return Generation==expected&&Connected;}
    public bool Busy {get{lock(running)return running.Count!=0;}}
    public bool Maintenance {get{lock(running)return maintenance;}}
    public bool ReserveIdle(){lock(running){if(running.Count!=0)return false;maintenance=true;return true;}}
    public void ReserveUpdate(){lock(running)maintenance=true;}
    public async Task DrainForUpdate(){
        updating=true;for(int i=0;i<40&&Busy;i++)await Task.Delay(50);
        foreach(var item in journal.All())if(J.S((Dictionary<string,object>)item.Value,"state")=="started")journal.Record(item.Key,"outcome_unknown",J.Obj("error","interrupted_for_update"));
        await Task.WhenAny(Flush(),Task.Delay(1000));
    }
    public void Resume(){lock(running)maintenance=false;}
    public void Reconnect(){var s=socket;if(s!=null)s.Abort();}
    public void Dispose(){lifetime.Cancel();Reconnect();}
    public async Task SendCurrent(Dictionary<string,object> value,int expected) {
        byte[] data=Encoding.UTF8.GetBytes(J.Text(value));if(data.Length>4*1024*1024)throw new InvalidDataException("message_too_large");
        await writer.WaitAsync(lifetime.Token);
        try{if(!IsCurrent(expected))throw new IOException("retired_connection");var current=socket;await current.SendAsync(new ArraySegment<byte>(data),WebSocketMessageType.Text,true,lifetime.Token);}
        finally{writer.Release();}
    }
    public async Task Send(Dictionary<string,object> value) {
        byte[] data=Encoding.UTF8.GetBytes(J.Text(value));if(data.Length>4*1024*1024)throw new InvalidDataException("message_too_large");
        var s=socket;if(s==null)throw new IOException("disconnected");
        await writer.WaitAsync(lifetime.Token);try{await s.SendAsync(new ArraySegment<byte>(data),WebSocketMessageType.Text,true,lifetime.Token);}finally{writer.Release();}
    }
    async Task<Dictionary<string,object>> Receive(ClientWebSocket s,CancellationToken token) {
        using(var data=new MemoryStream()) {
            byte[] b=new byte[65536];WebSocketReceiveResult r;
            do {r=await s.ReceiveAsync(new ArraySegment<byte>(b),token);if(r.MessageType==WebSocketMessageType.Close)throw new IOException("closed");
                if(data.Length+r.Count>4*1024*1024)throw new InvalidDataException("message_too_large");data.Write(b,0,r.Count);
            }while(!r.EndOfMessage);
            return J.Parse(Encoding.UTF8.GetString(data.ToArray()));
        }
    }
    public async Task Run() {
        int attempt=0;
        while(!lifetime.IsCancellationRequested) {
            using(var s=new ClientWebSocket())using(var linked=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token)) {
                Interlocked.Increment(ref generation);socket=s;
                try {
                    s.Options.SetRequestHeader("X-Agent-Token",config.Token);
                    if(config.BasicUser!="")s.Options.SetRequestHeader("Authorization",config.Basic);
                    s.Options.KeepAliveInterval=TimeSpan.FromSeconds(10);
                    var uri=new UriBuilder(config.Endpoint+"/v1/devices/"+Uri.EscapeDataString(config.Device)+"/ws");uri.Scheme="wss";
                    linked.CancelAfter(15000);await s.ConnectAsync(uri.Uri,linked.Token);linked.CancelAfter(10000);
                    if(J.S(await Receive(s,linked.Token),"type")!="hello")throw new InvalidDataException("invalid_hello");
                    linked.CancelAfter(Timeout.Infinite);confirmed=true;attempt=0;if(Status!=null)Status("Подключён");
                    await Flush();
                    var heartbeat=Heartbeat(s,linked.Token);
                    Exception receiveError=null;
                    try{while(!linked.IsCancellationRequested){linked.CancelAfter(35000);var message=await Receive(s,linked.Token);linked.CancelAfter(Timeout.Infinite);Handle(message);}}
                    catch(Exception e){receiveError=e;}
                    linked.Cancel();await heartbeat;
                    if(receiveError!=null)throw receiveError;
                }catch(Exception){if(Status!=null&&!lifetime.IsCancellationRequested)Status("Нет соединения · повторная попытка");}
                finally{confirmed=false;linked.Cancel();s.Abort();if(Object.ReferenceEquals(socket,s))socket=null;Interlocked.Increment(ref generation);if(Disconnected!=null)Disconnected();}
            }
            try{await Task.Delay(Math.Min(30000,500*(1<<Math.Min(attempt++,6))),lifetime.Token);}catch(OperationCanceledException){}
        }
    }
    async Task Heartbeat(ClientWebSocket s,CancellationToken token) {
        try{while(!token.IsCancellationRequested){await Task.Delay(10000,token);await Send(J.Obj("type","heartbeat"));}}
        catch{if(!token.IsCancellationRequested)s.Abort();}
    }
    void Handle(Dictionary<string,object> message) {
        string type=J.S(message,"type"),id=J.S(message,"id");
        if(type=="ack"){journal.Ack(id);return;}
        if(type.StartsWith("stream_",StringComparison.Ordinal)){lock(running){if(maintenance&&type=="stream_open")return;if(Event!=null)Event(message,Generation);}return;}
        if(type!="command"||id.Length==0||id.Length>128)return;
        var payload=message.ContainsKey("payload")?message["payload"] as Dictionary<string,object>:null;
        string op=payload==null?"":J.S(payload,"op");bool control=op=="browser_extension_end"||op=="browser_extension_status"||op=="computer_stop"||op=="computer_status";
        // Reserve bounded control slots so four long goals cannot starve Stop/status.
        lock(running){if(maintenance||running.Contains(id)||running.Count>=(control?8:4))return;running.Add(id);}
        // The async job is isolated; exceptions never escape as unobserved task failures.
        Work(message,id);
    }
    async void Work(Dictionary<string,object> message,string id) {
        int acceptedGeneration=Generation;
        try {
            var old=journal.Get(id);
            if(old!=null){if(!J.B(old,"acknowledged"))await Result(id,old);return;}
            if(J.N(message,"expires",0)<J.Now){journal.Record(id,"expired",J.Obj("error","expired"));await Result(id,journal.Get(id));return;}
            journal.Record(id,"started",J.Obj());
            string state="completed";Dictionary<string,object> result;
            try{var payload=(Dictionary<string,object>)message["payload"];result=await Execute(payload,acceptedGeneration);object ok;if(J.S(payload,"op").StartsWith("browser_",StringComparison.Ordinal)&&result.TryGetValue("ok",out ok)&&ok is bool&&!(bool)ok)state=J.B(result,"unknownOutcome")?"outcome_unknown":"failed";}
            catch(OperationCanceledException){state="outcome_unknown";result=J.Obj("error","interrupted_for_update");}
            catch(TimeoutException){state="outcome_unknown";result=J.Obj("error","execution_timeout_outcome_unknown");}
            catch(Exception e){state="failed";result=J.Obj("error",e is InvalidDataException||e is OperationRefused?e.Message:"operation_failed","kind",e.GetType().Name);}
            if(updating&&J.S(journal.Get(id),"state")=="outcome_unknown"){await Result(id,journal.Get(id));return;}
            journal.Record(id,state,result);await Result(id,journal.Get(id));
        } catch { // A started entry remains unknown if finishing/storage/transport fails.
        } finally {lock(running)running.Remove(id);}
    }
    Task Result(string id,Dictionary<string,object> entry) {
        string state=J.S(entry,"state");return Send(J.Obj("type","result","id",id,"state",state=="started"?"outcome_unknown":state,"result",entry["result"]));
    }
    async Task Flush() {foreach(var item in journal.All()) {lock(running){if(running.Contains(item.Key))continue;}var d=(Dictionary<string,object>)item.Value;if(!J.B(d,"acknowledged"))await Result(item.Key,journal.Get(item.Key));}}
}
}

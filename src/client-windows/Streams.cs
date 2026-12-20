using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;

namespace @@stem@@Windows {
public sealed class Streams : IDisposable {
    sealed class Seat {
        public string Id;public int Epoch,Queued;public TcpClient Tcp;public ConPty Terminal;public volatile bool Closed;
        public Task Tail=Task.FromResult(0);
    }
    readonly Config config;readonly Transport transport;readonly object gate=new object();
    readonly Dictionary<string,Seat> seats=new Dictionary<string,Seat>();readonly HashSet<string> retired=new HashSet<string>();
    public Streams(Config config,Transport transport){this.config=config;this.transport=transport;}
    public int ActiveCount {get{lock(gate)return seats.Count;}}
    public void Dispose(){Retire();}
    public void Retire(){Seat[] old;lock(gate)old=seats.Values.ToArray();foreach(var seat in old)Close(seat,null,false);}
    bool Current(Seat seat){return !seat.Closed&&transport.IsCurrent(seat.Epoch);}
    async Task Send(Seat seat,string type,params object[] values){if(!Current(seat))return;var d=J.Obj("type",type,"stream",seat.Id);for(int i=0;i<values.Length;i+=2)d.Add((string)values[i],values[i+1]);await transport.SendCurrent(d,seat.Epoch);}
    void Close(Seat seat,string error=null,bool notify=true){
        lock(gate){if(seat.Closed)return;seat.Closed=true;seats.Remove(seat.Id);retired.Add(seat.Id);}if(seat.Tcp!=null)seat.Tcp.Close();if(seat.Terminal!=null)seat.Terminal.Dispose();
        if(notify&&transport.IsCurrent(seat.Epoch)){var ignored=FinishMessage(seat,error);}
    }
    async Task FinishMessage(Seat seat,string error){try{await transport.SendCurrent(error==null?J.Obj("type","stream_close","stream",seat.Id):J.Obj("type","stream_error","stream",seat.Id,"error",error),seat.Epoch);}catch{}}
    public void Handle(Dictionary<string,object> m,int epoch){
        if(!transport.IsCurrent(epoch))return;string id=J.S(m,"stream"),type=J.S(m,"type");if(id.Length!=32||!id.All(Uri.IsHexDigit))return;
        Seat seat;
        lock(gate){
            if(type=="stream_open"){
                if(seats.ContainsKey(id)||retired.Contains(id))return;
                seat=new Seat {Id=id,Epoch=epoch};
                if(seats.Count>=16||retired.Count>=10000){var ignored=FinishMessage(seat,"Stream capacity reached");return;}
                seats.Add(id,seat);
            }else if(!seats.TryGetValue(id,out seat)||seat.Epoch!=epoch)return;
        }
        if(type=="stream_open"){Open(seat,m);return;}
        if(type=="stream_close"){Close(seat);return;}
        if(type=="stream_data"){
            try{byte[] data=Convert.FromBase64String(J.S(m,"data"));if(data.Length>65536)throw new InvalidDataException();
                if(Interlocked.Add(ref seat.Queued,data.Length)>1048576){Interlocked.Add(ref seat.Queued,-data.Length);throw new InvalidDataException();}
                lock(gate)seat.Tail=Write(seat,data,seat.Tail);
            }catch{Close(seat,"Invalid stream data / backpressure limit");}
        }else if(type=="stream_resize"){
            try{int cols=checked((int)ProtocolValue.Number(m,"cols",20,500)),rows=checked((int)ProtocolValue.Number(m,"rows",5,200));
                if(cols!=J.N(m,"cols",0)||rows!=J.N(m,"rows",0))throw new InvalidDataException();lock(gate)seat.Tail=Resize(seat,cols,rows,seat.Tail);
            }catch{Close(seat,"Invalid terminal resize");}
        }
    }
    async void Open(Seat seat,Dictionary<string,object> m){
        try{
            if(J.S(m,"kind")=="pty"){
                string cwd=config.PathFor(J.S(m,"cwd")==""?config.Workspace:J.S(m,"cwd"));
                int cols=checked((int)ProtocolValue.Number(m,"cols",20,500)),rows=checked((int)ProtocolValue.Number(m,"rows",5,200));
                if(cols!=J.N(m,"cols",0)||rows!=J.N(m,"rows",0))throw new InvalidDataException();
                var terminal=await Task.Run(()=>new ConPty(cwd,cols,rows));
                lock(gate){if(!Current(seat)){terminal.Dispose();return;}seat.Terminal=terminal;}
                await Send(seat,"stream_opened");byte[] bytes=new byte[32768];
                while(Current(seat)){int n=terminal.Read(bytes);if(n<0)break;if(n==0)await Task.Delay(20);else await Send(seat,"stream_data","data",Convert.ToBase64String(bytes,0,n));}
                Close(seat);return;
            }
            if(J.S(m,"kind")!="tcp")throw new OperationRefused("Unsupported stream kind");
            string host=J.S(m,"host","127.0.0.1");double port=J.N(m,"port",0);
            if(!config.TunnelHosts.Contains(host)||port<1||port>65535||port!=Math.Floor(port))throw new OperationRefused("Tunnel target not allowed");
            IPAddress address;bool literal=IPAddress.TryParse(host,out address);if(host=="localhost"){address=IPAddress.Loopback;literal=true;}
            var tcp=new TcpClient(literal?address.AddressFamily:AddressFamily.InterNetwork);
            lock(gate){if(!Current(seat)){tcp.Close();return;}seat.Tcp=tcp;}
            var connect=literal?tcp.ConnectAsync(address,(int)port):tcp.ConnectAsync(host,(int)port);
            if(await Task.WhenAny(connect,Task.Delay(10000))!=connect)throw new TimeoutException();await connect;
            if(!Current(seat)){Close(seat,null,false);return;}
            await Send(seat,"stream_opened");var stream=tcp.GetStream();byte[] buffer=new byte[32768];
            while(Current(seat)){int count=await stream.ReadAsync(buffer,0,buffer.Length);if(count==0)break;await Send(seat,"stream_data","data",Convert.ToBase64String(buffer,0,count));}
            Close(seat);
        }catch{Close(seat,"TCP stream closed or unavailable");}
    }
    async Task Write(Seat seat,byte[] data,Task previous){
        try{
            await previous;if(!Current(seat))throw new IOException();
            Task write;if(seat.Terminal!=null)write=seat.Terminal.Write(data);else {if(seat.Tcp==null||!seat.Tcp.Connected)throw new IOException();write=seat.Tcp.GetStream().WriteAsync(data,0,data.Length);}
            if(await Task.WhenAny(write,Task.Delay(10000))!=write)throw new TimeoutException();await write;
        }catch{Close(seat,"TCP write stopped");}
        finally{Interlocked.Add(ref seat.Queued,-data.Length);}
    }
    async Task Resize(Seat seat,int cols,int rows,Task previous){
        try{await previous;if(!Current(seat)||seat.Terminal==null)throw new IOException();var resize=Task.Run(()=>seat.Terminal.Resize(cols,rows));if(await Task.WhenAny(resize,Task.Delay(10000))!=resize)throw new TimeoutException();await resize;}
        catch{Close(seat,"Terminal resize stopped");}
    }
}
}

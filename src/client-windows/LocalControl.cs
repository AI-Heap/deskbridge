using System;
using System.IO;
using System.IO.Pipes;
using System.Threading.Tasks;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Diagnostics;
using System.Collections.Generic;

namespace @@stem@@Windows {
// Same-user maintenance only: no arbitrary exec/input/consent or credentials.
// Updates can only launch the existing pinned updater and its confirmation UI.
// Any same-user process could already terminate this app; this endpoint adds a
// graceful idle-only path and never crosses user/session or elevation bounds.
public sealed class LocalControl : IDisposable {
    public static string Name {get{return "@@vendor@@.@@stem@@Agent.Control.v1."+WindowsIdentity.GetCurrent().User.Value+"."+Process.GetCurrentProcess().SessionId;}}
    readonly Func<Func<Task<Dictionary<string,object>>>,Task<Dictionary<string,object>>> ui;
    readonly Func<bool> reserve;readonly Action exit;readonly Func<Dictionary<string,object>> snapshot;readonly Func<string,Dictionary<string,object>> maintenanceAction;readonly Func<Task<bool>> prepareUpdate;bool stopped;NamedPipeServerStream listener;
    public LocalControl(Func<Func<Task<Dictionary<string,object>>>,Task<Dictionary<string,object>>> ui,Func<bool> reserve,Action exit,Func<Dictionary<string,object>> snapshot=null,Func<string,Dictionary<string,object>> maintenanceAction=null,Func<Task<bool>> prepareUpdate=null){this.prepareUpdate=prepareUpdate;this.ui=ui;this.reserve=reserve;this.exit=exit;this.snapshot=snapshot;this.maintenanceAction=maintenanceAction;Task.Run(()=>Run());}
    async Task Run(){
        while(!stopped){bool retry=false;
            try{
                var acl=new PipeSecurity();acl.SetAccessRuleProtection(true,false);acl.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User,PipeAccessRights.FullControl,AccessControlType.Allow));
                using(var pipe=new NamedPipeServerStream(Name,PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,4096,4096,acl)){
                    listener=pipe;if(stopped)return;await pipe.WaitForConnectionAsync();BrowserIdentity.SameUserSession(BrowserWire.ClientPid(pipe));
                    var read=BrowserWire.Read(pipe);if(await Task.WhenAny(read,Task.Delay(3000))!=read)throw new IOException();var request=await read;string type=J.S(request,"type");
                    bool quit=false;var result=await ui(async()=>{
                        if(type=="prepare_update"&&prepareUpdate!=null){bool updateReady=await prepareUpdate();quit=updateReady;return J.Obj("v",1,"ok",updateReady,"pid",Process.GetCurrentProcess().Id);}
                        if((type=="check_updates"||type=="install_update")&&maintenanceAction!=null)return J.Obj("v",1,"ok",true,"pid",Process.GetCurrentProcess().Id,"details",maintenanceAction(type));
                        if(type!="prepare_exit"&&type!="status")return J.Obj("v",1,"ok",false,"error","unsupported_control");
                        bool ready=type=="prepare_exit"&&reserve();quit=ready;return J.Obj("v",1,"ok",type=="status"||ready,"busy",type=="prepare_exit"&&!ready,"pid",Process.GetCurrentProcess().Id,"details",type=="status"&&snapshot!=null?snapshot():J.Obj());
                    });
                    bool sent=false;try{await BrowserWire.Write(pipe,result);sent=true;}catch{}
                    // A lost receipt must not strand a reserved shutdown forever.
                    if(!sent&&!quit)throw new IOException("control_write_failed");
                    if(quit){await Task.Delay(150);await ui(()=>{exit();return Task.FromResult(J.Obj());});return;}
                }
            }catch{retry=true;}
            if(retry&&!stopped)await Task.Delay(300);
        }
    }
    public void Dispose(){stopped=true;try{if(listener!=null)listener.Dispose();}catch{}}
    public static async Task<Dictionary<string,object>> Request(string command){
        using(var pipe=new NamedPipeClientStream(".",Name,PipeDirection.InOut,PipeOptions.Asynchronous)){
            pipe.Connect(1500);int pid=BrowserWire.ServerPid(pipe);BrowserIdentity.SameUserSession(pid);if(!Path.GetFileName(NativeIdentity.Image(pid)).Equals("@@stem@@Agent.exe",StringComparison.OrdinalIgnoreCase))throw new OperationRefused("control_server_identity");
            await BrowserWire.Write(pipe,J.Obj("v",1,"type",command));var read=BrowserWire.Read(pipe);if(await Task.WhenAny(read,Task.Delay(5000))!=read)throw new IOException("control_timeout");var reply=await read;if(J.N(reply,"pid",0)!=pid)throw new OperationRefused("control_server_pid");return reply;
        }
    }
}
}

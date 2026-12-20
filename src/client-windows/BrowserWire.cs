using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.IO.Pipes;
using System.Diagnostics;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace @@stem@@Windows {
public static class BrowserWire {
    public const string Origin="chrome-extension://@@extension_id@@/";
    public const string Host="@@namespace@@.@@lower@@_browser";public const int MaxFrame=900000;
    public static string PipeName {get{return "@@vendor@@.@@stem@@Agent.Browser.v1."+WindowsIdentity.GetCurrent().User.Value+"."+Process.GetCurrentProcess().SessionId;}}
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe,out uint pid);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe,out uint pid);
    public static int ClientPid(NamedPipeServerStream pipe){uint pid;if(!GetNamedPipeClientProcessId(pipe.SafePipeHandle,out pid))throw new OperationRefused("native_client_pid");return checked((int)pid);}
    public static int ServerPid(NamedPipeClientStream pipe){uint pid;if(!GetNamedPipeServerProcessId(pipe.SafePipeHandle,out pid))throw new OperationRefused("native_server_pid");return checked((int)pid);}
    static async Task Exact(Stream stream,byte[] bytes){int offset=0;while(offset<bytes.Length){int n=await stream.ReadAsync(bytes,offset,bytes.Length-offset);if(n==0)throw new EndOfStreamException();offset+=n;}}
    public static async Task<Dictionary<string,object>> Read(Stream stream){
        byte[] header=new byte[4];await Exact(stream,header);uint size=BitConverter.ToUInt32(header,0);if(size<1||size>MaxFrame)throw new InvalidDataException("browser_frame_limit");byte[] body=new byte[size];await Exact(stream,body);var value=J.Parse(new UTF8Encoding(false,true).GetString(body));if(J.N(value,"v",0)!=1)throw new InvalidDataException("browser_protocol");return value;
    }
    public static async Task Write(Stream stream,Dictionary<string,object> value){
        byte[] data=Encoding.UTF8.GetBytes(J.Text(value));if(data.Length<1||data.Length>MaxFrame)throw new InvalidDataException("browser_frame_limit");byte[] h=BitConverter.GetBytes(data.Length);await stream.WriteAsync(h,0,h.Length);await stream.WriteAsync(data,0,data.Length);await stream.FlushAsync();
    }
    public static async Task<int> NativeHost(string[] args){
        try{
            if(args.Length<1||args.Length>2||args[0]!=Origin||args.Length==2&&(!args[1].StartsWith("--parent-window=",StringComparison.Ordinal)||!System.Text.RegularExpressions.Regex.IsMatch(args[1],"^--parent-window=[0-9]+$"))){try{Console.Error.WriteLine("@@stem@@ native: invalid_origin_or_arguments");}catch{}return 2;}
            var parent=BrowserIdentity.Parent(Process.GetCurrentProcess().Id);string hash=J.Hash(File.ReadAllBytes(BrowserIdentity.OwnImage));
            using(var pipe=new NamedPipeClientStream(".",PipeName,PipeDirection.InOut,PipeOptions.Asynchronous)){
                pipe.Connect(3000);uint pid;if(!GetNamedPipeServerProcessId(pipe.SafePipeHandle,out pid))return 3;BrowserIdentity.SameApp(checked((int)pid),hash);
                await Write(pipe,J.Obj("v",1,"type","native","browser",parent.Browser,"origin",Origin));
                // Each direction has exactly one writer. Exit when either ends;
                // do not wait for a blocked stdin read after the pipe retired.
                Stream stdin=Console.OpenStandardInput(),stdout=Console.OpenStandardOutput();
                var up=Task.Run(async()=>{while(true)await Write(pipe,await Read(stdin));});
                var down=Task.Run(async()=>{while(true)await Write(stdout,await Read(pipe));});
                await Task.WhenAny(up,down);return 0;
            }
        }catch(Exception e){try{Console.Error.WriteLine("@@stem@@ native: "+(e is OperationRefused||e is InvalidDataException?e.Message:e.GetType().Name));}catch{}return 1;}
    }
}
}

using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Diagnostics;
using System.Threading;

// Harmless single-client, loopback-only native streaming receiver.
public static class WindowsEchoFixture {
    public static int Main(string[] args){
        if(args.Length!=1)return 2;Directory.CreateDirectory(args[0]);var listener=new TcpListener(IPAddress.Loopback,0);
        try{
            listener.Start();File.WriteAllText(Path.Combine(args[0],"port.txt"),((IPEndPoint)listener.LocalEndpoint).Port.ToString());
            var clock=Stopwatch.StartNew();while(!listener.Pending()){if(clock.Elapsed.TotalSeconds>90)return 3;Thread.Sleep(20);}
            using(var client=listener.AcceptTcpClient()){
                client.ReceiveTimeout=10000;client.SendTimeout=10000;var stream=client.GetStream();byte[] b=new byte[32768];int n;long total=0;
                while((n=stream.Read(b,0,b.Length))>0){stream.Write(b,0,n);total+=n;}
                File.WriteAllText(Path.Combine(args[0],"received.txt"),total.ToString());
            }return 0;
        }catch{return 1;}finally{listener.Stop();}
    }
}

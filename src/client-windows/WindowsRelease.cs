using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;

namespace @@stem@@Windows {
public sealed class WindowsRelease {
    public string Version,Url,Sha;public int Build,Minimum;public long Size;
    public static WindowsRelease Shape(Dictionary<string,object> p){
        var r=new WindowsRelease {Version=J.S(p,"version"),Url=J.S(p,"url"),Sha=J.S(p,"sha256")};
        double build=J.N(p,"build",0),size=J.N(p,"size",0),minimum=J.N(p,"minimum_windows_build",0);
        if(J.S(p,"platform")!="windows-x64"||!Regex.IsMatch(r.Version,@"^[0-9]+\.[0-9]+\.[0-9]+(?:-preview\.[0-9]+)?$")||build<1||build>Int32.MaxValue||build!=Math.Floor(build)||size<1||size>536870912||size!=Math.Floor(size)||minimum<17763||minimum>Int32.MaxValue||minimum!=Math.Floor(minimum)||!Regex.IsMatch(r.Sha,"^[a-f0-9]{64}$"))throw new OperationRefused("invalid_windows_release");
        r.Build=(int)build;r.Size=(long)size;r.Minimum=(int)minimum;
        if(r.Url!="@@server@@/updates/windows/@@stem@@Agent-"+r.Version+"-"+r.Build+"-Setup.exe")throw new OperationRefused("invalid_windows_release_url");return r;
    }
    public static WindowsRelease Verify(byte[] envelope){
        using(var cert=Certificate())using(var rsa=new RSACryptoServiceProvider(new CspParameters(24))){rsa.PersistKeyInCsp=false;rsa.ImportParameters(((RSA)cert.PublicKey.Key).ExportParameters(false));return VerifyWith(envelope,rsa);}
    }
    internal static WindowsRelease VerifyWith(byte[] envelope,RSACryptoServiceProvider rsa){
        if(envelope.Length>16384)throw new OperationRefused("release_envelope_limit");var e=J.Parse(Encoding.UTF8.GetString(envelope));byte[] payload=Convert.FromBase64String(J.S(e,"payload")),signature=Convert.FromBase64String(J.S(e,"signature"));
        if(payload.Length>12000||!rsa.VerifyData(payload,CryptoConfig.MapNameToOID("SHA256"),signature))throw new OperationRefused("release_signature");return Shape(J.Parse(Encoding.UTF8.GetString(payload)));
    }
    static X509Certificate2 Certificate(){
        using(var stream=Assembly.GetExecutingAssembly().GetManifestResourceStream("@@stem@@.UpdateCertificate")){
            if(stream==null)throw new OperationRefused("release_pin_missing");using(var reader=new StreamReader(stream)){string pem=reader.ReadToEnd();string body=String.Join("",pem.Split(new[]{'\r','\n'},StringSplitOptions.RemoveEmptyEntries).Where(s=>!s.StartsWith("-----",StringComparison.Ordinal)));return new X509Certificate2(Convert.FromBase64String(body));}
        }
    }
    internal static int PinBits(){using(var cert=Certificate())return ((RSA)cert.PublicKey.Key).KeySize;}
    public void FileMatches(string path){var info=new FileInfo(path);if(info.Length!=Size)throw new OperationRefused("release_size");using(var file=File.OpenRead(path))using(var hash=SHA256.Create())if(BitConverter.ToString(hash.ComputeHash(file)).Replace("-","").ToLowerInvariant()!=Sha)throw new OperationRefused("release_hash");}
    public static void HighWater(WindowsRelease value,int current,int highest){if(value.Build<Math.Max(current,highest))throw new OperationRefused("release_rollback");}
}

// Public anonymous requests only. No Config/token/cookies/device IDs are inputs.
public static class WindowsReleaseNetwork {
    public const string Feed="@@server@@/updates/windows/latest.json";
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern SafeFileHandle CreateFileW(string name,uint access,uint share,IntPtr security,uint disposition,uint attributes,IntPtr template);
    internal static void MarkInternetZone(string path,string url){
        // .NET Framework rejects alternate data stream paths in File.WriteAllText.
        // Open the Windows stream directly; retain MOTW rather than suppress it.
        using(var handle=CreateFileW(Path.GetFullPath(path)+":Zone.Identifier",0x40000000,0,IntPtr.Zero,2,0x80,IntPtr.Zero)){
            if(handle.IsInvalid)throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            using(var stream=new FileStream(handle,FileAccess.Write)){byte[] bytes=Encoding.UTF8.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\nHostUrl="+url+"\r\n");stream.Write(bytes,0,bytes.Length);stream.Flush(true);}
        }
    }

    static HttpWebRequest Request(string url){
        if(!url.StartsWith("@@server@@/updates/windows/",StringComparison.Ordinal))throw new OperationRefused("release_host");
        var r=(HttpWebRequest)WebRequest.Create(url);r.AllowAutoRedirect=false;r.Credentials=null;r.UseDefaultCredentials=false;r.PreAuthenticate=false;r.CookieContainer=null;r.CachePolicy=new System.Net.Cache.RequestCachePolicy(System.Net.Cache.RequestCacheLevel.NoCacheNoStore);r.UserAgent="@@stem@@Agent-Windows";return r;
    }
    public static async Task<byte[]> Manifest(){
        var request=Request(Feed);using(var deadline=new CancellationTokenSource(20000))using(deadline.Token.Register(request.Abort))using(var response=(HttpWebResponse)await request.GetResponseAsync()){
            if(response.StatusCode!=HttpStatusCode.OK)throw new IOException("release_http");using(var data=new MemoryStream())using(var stream=response.GetResponseStream()){
                byte[] buffer=new byte[4096];int n;while((n=await stream.ReadAsync(buffer,0,buffer.Length,deadline.Token))>0){if(data.Length+n>16384)throw new OperationRefused("release_envelope_limit");data.Write(buffer,0,n);}return data.ToArray();
            }
        }
    }
    public static async Task<string> Download(WindowsRelease release,Store store){
        string directory=Path.Combine(store.Root,"downloads",Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);string path=Path.Combine(directory,"@@stem@@Setup.exe");var request=Request(release.Url);bool done=false;
        try{using(var deadline=new CancellationTokenSource(600000))using(deadline.Token.Register(request.Abort))using(var response=(HttpWebResponse)await request.GetResponseAsync()){
            if(response.StatusCode!=HttpStatusCode.OK||response.ContentLength!=-1&&response.ContentLength!=release.Size)throw new IOException("release_http_size");
            using(var target=new FileStream(path,FileMode.CreateNew,FileAccess.Write,FileShare.None))using(var source=response.GetResponseStream()){
                byte[] b=new byte[65536];long size=0;int n;while((n=await source.ReadAsync(b,0,b.Length,deadline.Token))>0){size+=n;if(size>release.Size)throw new OperationRefused("release_size");target.Write(b,0,n);}target.Flush(true);
            }
        }release.FileMatches(path);MarkInternetZone(path,release.Url);done=true;return path;}
        finally{if(!done)try{Directory.Delete(directory,true);}catch{}}
    }
}
}

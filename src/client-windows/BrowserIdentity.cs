using System;
using System.IO;
using System.Linq;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Security.Cryptography.X509Certificates;
using System.Text;

namespace @@stem@@Windows {
public sealed class BrowserParent {public string Browser,Path;public int Pid;public long StartTicks;}
public static class BrowserIdentity {
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]struct TrustFile {public uint size;[MarshalAs(UnmanagedType.LPWStr)]public string path;public IntPtr file,subject;}
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]struct TrustData {public uint size;public IntPtr callback,client;public uint ui,revocation,choice;public IntPtr file;public uint action;public IntPtr state;[MarshalAs(UnmanagedType.LPWStr)]public string url;public uint flags,context;public IntPtr signature;}
    [DllImport("wintrust.dll",ExactSpelling=true)]static extern int WinVerifyTrust(IntPtr window,ref Guid action,ref TrustData data);
    [DllImport("advapi32.dll",SetLastError=true)]static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
    [DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr h);
    public static string OwnImage {get{return Process.GetCurrentProcess().MainModule.FileName;}}
    public static string Sid(int pid){IntPtr p=NativeIdentity.OpenProcess(0x1000,false,pid);if(p==IntPtr.Zero)throw new OperationRefused("peer_process_query");try{IntPtr token;if(!OpenProcessToken(p,8,out token))throw new OperationRefused("peer_user_unavailable");try{using(var identity=new WindowsIdentity(token))return identity.User.Value;}finally{CloseHandle(token);}}finally{CloseHandle(p);}}
    public static void SameUserSession(int pid){using(var p=Process.GetProcessById(pid))using(var self=Process.GetCurrentProcess()){if(p.SessionId!=self.SessionId||Sid(pid)!=WindowsIdentity.GetCurrent().User.Value)throw new OperationRefused("native_peer_user_session");}}
    public static void SameApp(int pid,string hash){
        SameUserSession(pid);using(var p=Process.GetProcessById(pid)){
            string image=NativeIdentity.Image(pid);if(!String.Equals(image,OwnImage,StringComparison.OrdinalIgnoreCase)||J.Hash(File.ReadAllBytes(image))!=hash)throw new OperationRefused("native_peer_image");
        }
    }
    static bool Signed(string path,string[] names){
        var file=new TrustFile {size=(uint)Marshal.SizeOf(typeof(TrustFile)),path=path};IntPtr ptr=Marshal.AllocHGlobal(Marshal.SizeOf(typeof(TrustFile)));Marshal.StructureToPtr(file,ptr,false);
        var data=new TrustData {size=(uint)Marshal.SizeOf(typeof(TrustData)),ui=2,choice=1,file=ptr,action=1,flags=0x1000};Guid action=new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");
        try{if(WinVerifyTrust(new IntPtr(-1),ref action,ref data)!=0)return false;using(var cert=new X509Certificate2(X509Certificate.CreateFromSignedFile(path)))return names.Contains(cert.GetNameInfo(X509NameType.SimpleName,false));}
        catch{return false;}finally{data.action=2;WinVerifyTrust(new IntPtr(-1),ref action,ref data);Marshal.DestroyStructure(ptr,typeof(TrustFile));Marshal.FreeHGlobal(ptr);}
    }
    internal static bool CatalogCommand(string command){
        // Windows cmd.exe is catalog-signed on the actual test machine.
        // CreateFromSignedFile only understands embedded signatures. Use the
        // stock, exact-path Security cmdlet to validate the catalog binding;
        // never substitute a path/name check for a valid Microsoft signature.
        string system=Environment.GetFolderPath(Environment.SpecialFolder.System);
        string ps=Path.Combine(system,"WindowsPowerShell","v1.0","powershell.exe");
        string module=Path.Combine(system,"WindowsPowerShell","v1.0","Modules","Microsoft.PowerShell.Security","Microsoft.PowerShell.Security.psd1");
        string code="$ErrorActionPreference='Stop';Import-Module -Name '"+module.Replace("'","''")+"' -Force;$@@lower@@Signature=Microsoft.PowerShell.Security\\Get-AuthenticodeSignature -LiteralPath '"+command.Replace("'","''")+"';if($@@lower@@Signature.Status.ToString() -ne 'Valid'){exit 3};[Console]::Write($@@lower@@Signature.SignerCertificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName,$false))";
        var info=new ProcessStartInfo(ps,"-NoLogo -NoProfile -NonInteractive -EncodedCommand "+Convert.ToBase64String(Encoding.Unicode.GetBytes(code))){UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true};
        try{using(var p=Process.Start(info)){if(!p.WaitForExit(3000)){try{p.Kill();p.WaitForExit(500);}catch{}return false;}return p.ExitCode==0&&p.StandardOutput.ReadToEnd()=="Microsoft Windows";}}catch{return false;}
    }
    public static readonly string[] Supported=new[]{"edge","chrome","yandex"};
    public static string DisplayName(string browser){return browser=="edge"?"Microsoft Edge":browser=="chrome"?"Google Chrome":browser=="yandex"?"Яндекс Браузер":throwUnsupported();}
    static string throwUnsupported(){throw new OperationRefused("unsupported_browser");}
    public static string RegistryPath(string browser){
        string vendor=browser=="edge"?"Microsoft\\Edge":browser=="chrome"?"Google\\Chrome":browser=="yandex"?"Yandex\\YandexBrowser":throwUnsupported();
        return "Software\\"+vendor+"\\NativeMessagingHosts\\"+BrowserWire.Host;
    }
    static string[] Paths(string browser){
        string local=Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),program=Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),x86=Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        if(browser=="edge")return new[]{Path.Combine(program,"Microsoft","Edge","Application","msedge.exe"),Path.Combine(x86,"Microsoft","Edge","Application","msedge.exe")};
        if(browser=="chrome")return new[]{Path.Combine(program,"Google","Chrome","Application","chrome.exe"),Path.Combine(x86,"Google","Chrome","Application","chrome.exe"),Path.Combine(local,"Google","Chrome","Application","chrome.exe")};
        if(browser=="yandex")return new[]{Path.Combine(program,"Yandex","YandexBrowser","Application","browser.exe"),Path.Combine(x86,"Yandex","YandexBrowser","Application","browser.exe"),Path.Combine(local,"Yandex","YandexBrowser","Application","browser.exe")};
        throw new OperationRefused("unsupported_browser");
    }
    static string Classify(string path){
        foreach(string browser in Supported){
            string[] publishers=browser=="edge"?new[]{"Microsoft Corporation"}:browser=="chrome"?new[]{"Google LLC","Google Inc"}:new[]{"YANDEX LLC"};
            if(Paths(browser).Any(p=>p.Equals(path,StringComparison.OrdinalIgnoreCase))&&Signed(path,publishers))return browser;
        }
        throw new OperationRefused("native_browser_signature_or_path");
    }
    public static string Installed(string browser){
        foreach(string path in Paths(browser))if(File.Exists(path)&&Classify(path)==browser)return path;
        throw new OperationRefused("supported_signed_browser_not_installed");
    }
    public static BrowserParent Parent(int hostPid){
        int parent=NativeIdentity.Parent(hostPid);SameUserSession(parent);BrowserParent result=null;DateTime childStart;
        using(var host=Process.GetProcessById(hostPid))childStart=host.StartTime;
        // Chromium versions may use one canonical, signed cmd.exe launcher.
        using(var shim=Process.GetProcessById(parent)){
            string command=NativeIdentity.Image(shim.Id);var commands=new[]{Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"cmd.exe"),Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.SystemX86),"cmd.exe")};
            if(commands.Any(p=>p.Equals(command,StringComparison.OrdinalIgnoreCase))){
                if(shim.StartTime>childStart||!Signed(command,new[]{"Microsoft Windows"})&&!CatalogCommand(command))throw new OperationRefused("native_launcher_identity");
                childStart=shim.StartTime;parent=NativeIdentity.Parent(parent);SameUserSession(parent);
            }
        }
        for(int depth=0;depth<8;depth++){
            using(var p=Process.GetProcessById(parent)){
                if(p.StartTime>childStart)throw new OperationRefused("native_parent_reused");
                string path=NativeIdentity.Image(p.Id);
                if(result!=null&&!path.Equals(result.Path,StringComparison.OrdinalIgnoreCase))break;
                string browser=result==null?Classify(path):result.Browser;SameUserSession(parent);
                if(result==null||p.MainWindowHandle!=IntPtr.Zero)result=new BrowserParent {Browser=browser,Path=path,Pid=parent,StartTicks=p.StartTime.ToUniversalTime().Ticks};
                if(p.MainWindowHandle!=IntPtr.Zero)return result;
                int next=NativeIdentity.Parent(parent);if(next<=0||next==parent)break;childStart=p.StartTime;parent=next;
            }
        }
        if(result==null)throw new OperationRefused("native_browser_parent_unavailable");return result;
    }
}
}

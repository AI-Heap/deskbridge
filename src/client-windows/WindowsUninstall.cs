using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Diagnostics;
using System.Collections.Generic;
using System.Windows.Forms;
using Microsoft.Win32;

namespace @@stem@@Windows {
public static class WindowsUninstall {
    public static int Run(string[] args){
        bool test=args[0]=="--test-uninstall";string root=test&&args.Length==3?Path.GetFullPath(args[1]):WindowsInstall.Root;
        if(test&&(args.Length!=3||!File.Exists(Path.Combine(root,".@@lower@@-owned-install-test"))))return 2;
        if(!test&&MessageBox.Show("Удалить @@acc@@ Агент? Настройки подключения останутся.","@@title@@",MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return 0;
        if(!test){try{var r=LocalControl.Request("prepare_exit").GetAwaiter().GetResult();if(!J.B(r,"ok"))return Busy();int pid=checked((int)J.N(r,"pid",0));try{using(var p=Process.GetProcessById(pid))if(!p.WaitForExit(5000))return Busy();}catch(ArgumentException){}}catch(TimeoutException){if(WindowsInstall.AgentMutexExists())return Busy();}catch(IOException){if(WindowsInstall.AgentMutexExists())return Busy();}}
        string temporary=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"@@vendor@@","@@name@@","uninstall",Guid.NewGuid().ToString("N"));new Store(temporary);
        File.WriteAllText(Path.Combine(temporary,".@@lower@@-uninstall-temp"),WindowsInstall.Product);string exe=Path.Combine(temporary,"@@stem@@Uninstall.exe");File.Copy(Process.GetCurrentProcess().MainModule.FileName,exe);
        string report=test?Path.GetFullPath(args[2]):Path.Combine(temporary,"result.json");if(test&&(!Path.GetDirectoryName(report).Equals(Path.GetDirectoryName(root),StringComparison.OrdinalIgnoreCase)||File.Exists(report)))return 2;
        string[] values={"--uninstall-worker",root,temporary,test?"1":"0",report};
        using(var p=Process.Start(new ProcessStartInfo(exe,String.Join(" ",values.Select(Jobs.Quote))){UseShellExecute=false,CreateNoWindow=true})){
            var clock=Stopwatch.StartNew();while(clock.Elapsed.TotalSeconds<5){if(File.Exists(Path.Combine(temporary,"ready")))return 0;if(p.HasExited)return 4;System.Threading.Thread.Sleep(50);}return 4;
        }
    }
    static int Busy(){MessageBox.Show("Сначала завершите задачи агента и управление экраном, затем повторите удаление.","@@title@@");return 3;}
    public static int Worker(string[] args){
        try{
            if(args.Length!=5)return 2;string root=Path.GetFullPath(args[1]),temporary=Path.GetFullPath(args[2]);bool test=args[3]=="1";string report=Path.GetFullPath(args[4]);
            int parent=NativeIdentity.Parent(Process.GetCurrentProcess().Id);BrowserIdentity.SameUserSession(parent);using(var p=Process.GetProcessById(parent)){
                if(J.Hash(File.ReadAllBytes(NativeIdentity.Image(parent)))!=J.Hash(File.ReadAllBytes(Process.GetCurrentProcess().MainModule.FileName)))return 2;
                if(!File.Exists(Path.Combine(temporary,".@@lower@@-uninstall-temp")))return 2;File.WriteAllText(Path.Combine(temporary,"ready"),"ready");if(!p.WaitForExit(5000))return 3;
            }
            var result=Clean(root,test);File.WriteAllText(report,J.Text(result));
            if(!test)MessageBox.Show(J.B(result,"removed")?"@@title@@ удалена. Настройки подключения сохранены.":"Удалены файлы @@gen@@. Изменённые или посторонние файлы оставлены на месте.","@@title@@");
            string script="$@@lower@@Trash='"+temporary.Replace("'","''")+"';for($@@lower@@Attempt=0;$@@lower@@Attempt -lt 10;$@@lower@@Attempt++){Start-Sleep -Milliseconds 500;try{if(Test-Path -LiteralPath ($@@lower@@Trash+'\\.@@lower@@-uninstall-temp')){Remove-Item -LiteralPath $@@lower@@Trash -Recurse -Force -ErrorAction Stop};break}catch{}}";
            string ps=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"WindowsPowerShell","v1.0","powershell.exe");Process.Start(new ProcessStartInfo(ps,"-NoProfile -NonInteractive -EncodedCommand "+Convert.ToBase64String(Encoding.Unicode.GetBytes(script))){UseShellExecute=false,CreateNoWindow=true});return 0;
        }catch{return 1;}
    }
    static Dictionary<string,object> Clean(string root,bool test){
        string marker=Path.Combine(root,".@@lower@@-installation.json");if(!File.Exists(marker)||J.S(J.Parse(File.ReadAllText(marker)),"product")!=WindowsInstall.Product||test&&!File.Exists(Path.Combine(root,".@@lower@@-owned-install-test"))||!test&&!root.Equals(WindowsInstall.Root,StringComparison.OrdinalIgnoreCase))throw new OperationRefused("uninstall_ownership");
        var policy=new Config {Workspace=root,Roots=new[]{root}};policy.PathFor(root);int removed=0,preserved=0;string versions=Path.Combine(root,"versions");
        if(Directory.Exists(versions))foreach(string version in Directory.GetDirectories(versions)){
            policy.PathFor(version);if(!System.Text.RegularExpressions.Regex.IsMatch(Path.GetFileName(version),"^[0-9]+$")){preserved++;continue;}
            string package=Path.Combine(version,"package.json");if(!File.Exists(package)){preserved++;continue;}var m=J.Parse(File.ReadAllText(package));if(J.S(m,"product")!=WindowsInstall.Product){preserved++;continue;}
            foreach(Dictionary<string,object> entry in (System.Collections.IEnumerable)m["files"]){string path=policy.PathFor(Path.Combine(version,J.S(entry,"path").Replace('/',Path.DirectorySeparatorChar)));if(!File.Exists(path))continue;
                if(J.Hash(File.ReadAllBytes(path))!=J.S(entry,"sha256")){preserved++;continue;}File.Delete(path);removed++;
            }
            string extension=policy.PathFor(Path.Combine(version,"browser-extension"));if(Directory.Exists(extension)&&!Directory.EnumerateFileSystemEntries(extension).Any())Directory.Delete(extension);
            if(Directory.EnumerateFileSystemEntries(version).All(p=>p==package)){File.Delete(package);Directory.Delete(version);}else preserved++;
        }
        if(!test)RemoveRegistration(root);
        if(Directory.Exists(versions)&&!Directory.EnumerateFileSystemEntries(versions).Any())Directory.Delete(versions);
        var known=new HashSet<string>(new[]{marker,Path.Combine(root,".@@lower@@-owned-install-test")},StringComparer.OrdinalIgnoreCase);
        var remaining=Directory.EnumerateFileSystemEntries(root).Where(p=>!known.Contains(p)).ToArray();
        if(remaining.Length==0){foreach(string p in Directory.GetFiles(root))File.Delete(p);Directory.Delete(root);}else preserved+=remaining.Length;
        return J.Obj("removed",preserved==0,"managed_files_removed",removed,"preserved",preserved,"settings_kept",true,"root",root);
    }
    static void RemoveRegistration(string root){
        const string key="Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\@@vendor@@@@stem@@Agent";
        using(var k=Registry.CurrentUser.OpenSubKey(key)){if(k==null||!(k.GetValue("InstallLocation") as string??"").Equals(root,StringComparison.OrdinalIgnoreCase))return;}
        Registry.CurrentUser.DeleteSubKeyTree(key,false);
        using(var run=Registry.CurrentUser.OpenSubKey("Software\\Microsoft\\Windows\\CurrentVersion\\Run",true)){string value=run==null?null:run.GetValue("@@vendor@@@@stem@@Agent") as string;if(value!=null&&value.StartsWith("\""+root+"\\versions\\",StringComparison.OrdinalIgnoreCase))run.DeleteValue("@@vendor@@@@stem@@Agent",false);}
        string shortcut=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs),"@@vendor@@","@@title@@.lnk");
        try{dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));dynamic link=shell.CreateShortcut(shortcut);if(((string)link.TargetPath).StartsWith(root+"\\",StringComparison.OrdinalIgnoreCase))File.Delete(shortcut);}catch{}
        foreach(string browser in BrowserIdentity.Supported)foreach(var view in new[]{RegistryView.Registry32,RegistryView.Registry64}){
            string host=BrowserIdentity.RegistryPath(browser);
            try{using(var hive=RegistryKey.OpenBaseKey(RegistryHive.CurrentUser,view)){
                string path;using(var h=hive.OpenSubKey(host))path=h==null?null:h.GetValue("") as string;if(path==null||!File.Exists(path))continue;
                string directory=Path.GetDirectoryName(path);if(!File.Exists(Path.Combine(directory,".@@lower@@-native-owned")))continue;var m=J.Parse(File.ReadAllText(path));
                if(J.S(m,"name")==BrowserWire.Host&&J.S(m,"path").StartsWith(root+"\\versions\\",StringComparison.OrdinalIgnoreCase))hive.DeleteSubKeyTree(host,false);
            }}catch{}
        }
        // Device identity and DPAPI state are intentionally not deleted.
    }
}
}

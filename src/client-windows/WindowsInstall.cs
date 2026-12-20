using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Reflection;
using System.Diagnostics;
using System.Collections.Generic;
using System.IO.Compression;
using System.Windows.Forms;
using System.Drawing;
using Microsoft.Win32;

namespace @@stem@@Windows {
public static class WindowsInstall {
    public const string Product="@@namespace@@.@@lower@@-agent.windows";
    const string UninstallKey="Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\@@vendor@@@@stem@@Agent";
    public static string Root {get{return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"Programs","@@vendor@@","@@name@@");}}
    public static bool HasPayload {get{using(var p=Assembly.GetExecutingAssembly().GetManifestResourceStream("@@stem@@.InstallPayload"))return p!=null;}}
    static readonly HashSet<string> allowed=new HashSet<string>(new[]{"@@stem@@Agent.exe","LICENSE.txt","browser-extension/background.js","browser-extension/commands.js","browser-extension/debugger.js","browser-extension/goal.js","browser-extension/identity.json","browser-extension/journal.js","browser-extension/manifest.json","browser-extension/popup.html","browser-extension/popup.js","browser-extension/protocol.js","browser-extension/README.md"},StringComparer.OrdinalIgnoreCase);
    static Config Policy(string root){return new Config {Workspace=root,Roots=new[]{root}};}
    public static Dictionary<string,object> Extract(string target){
        if(Directory.Exists(target))throw new OperationRefused("install_stage_exists");Directory.CreateDirectory(target);var policy=Policy(target);long total=0;
        try{using(var source=Assembly.GetExecutingAssembly().GetManifestResourceStream("@@stem@@.InstallPayload")){
            if(source==null)throw new OperationRefused("install_payload_missing");using(var zip=new ZipArchive(source,ZipArchiveMode.Read)){
                var manifest=zip.GetEntry("manifest.json");if(manifest==null||manifest.Length>16000)throw new OperationRefused("install_manifest");Dictionary<string,object> m;
                using(var r=new StreamReader(manifest.Open(),new UTF8Encoding(false,true)))m=J.Parse(r.ReadToEnd());
                double build=J.N(m,"build",0);if(J.S(m,"product")!=Product||J.S(m,"platform")!="windows-x64"||!System.Text.RegularExpressions.Regex.IsMatch(J.S(m,"version"),@"^[0-9]+\.[0-9]+\.[0-9]+(?:-preview\.[0-9]+)?$")||build<1||build>Int32.MaxValue||build!=Math.Floor(build))throw new OperationRefused("install_product");
                var files=(System.Collections.IEnumerable)m["files"];var seen=new HashSet<string>(StringComparer.OrdinalIgnoreCase);int count=0;
                foreach(Dictionary<string,object> file in files){
                    string name=J.S(file,"path"),sha=J.S(file,"sha256");double size=J.N(file,"size",-1);
                    if(!allowed.Contains(name)||!seen.Add(name)||size<1||size>16000000||size!=Math.Floor(size)||!System.Text.RegularExpressions.Regex.IsMatch(sha,"^[a-f0-9]{64}$"))throw new OperationRefused("install_file_policy");
                    total+=(long)size;if(total>64000000)throw new OperationRefused("install_size_limit");var entry=zip.GetEntry(name);if(entry==null||entry.Length!=(long)size)throw new OperationRefused("install_entry_size");
                    string path=policy.PathFor(Path.Combine(target,name.Replace('/',Path.DirectorySeparatorChar)));Directory.CreateDirectory(Path.GetDirectoryName(path));
                    using(var input=entry.Open())using(var output=new FileStream(path,FileMode.CreateNew,FileAccess.Write,FileShare.None)){
                        byte[] b=new byte[65536];long written=0;int n;while((n=input.Read(b,0,b.Length))>0){written+=n;if(written>size)throw new OperationRefused("install_entry_size");output.Write(b,0,n);}output.Flush(true);if(written!=size)throw new OperationRefused("install_entry_size");
                    }
                    if(J.Hash(File.ReadAllBytes(path))!=sha)throw new OperationRefused("install_entry_hash");count++;
                }
                if(!seen.Contains("@@stem@@Agent.exe")||zip.Entries.Count!=count+1||zip.Entries.Select(e=>e.FullName).Distinct(StringComparer.OrdinalIgnoreCase).Count()!=zip.Entries.Count)throw new OperationRefused("install_extra_or_duplicate_entry");
                byte[] pe=File.ReadAllBytes(Path.Combine(target,"@@stem@@Agent.exe"));if(pe.Length<128||pe[0]!=77||pe[1]!=90)throw new OperationRefused("install_not_pe");int offset=BitConverter.ToInt32(pe,60);if(offset<64||offset>pe.Length-26||BitConverter.ToUInt32(pe,offset)!=0x4550||BitConverter.ToUInt16(pe,offset+4)!=0x8664)throw new OperationRefused("install_not_win64");
                J.Atomic(Path.Combine(target,"package.json"),Encoding.UTF8.GetBytes(J.Text(m)));return m;
            }
        }}catch{try{Directory.Delete(target,true);}catch{}throw;}
    }
    static string Marker(string root){return Path.Combine(root,".@@lower@@-installation.json");}
    static void OwnRoot(string root){
        if(Directory.Exists(root)&&Directory.EnumerateFileSystemEntries(root).Any()){
            if(!File.Exists(Marker(root))||J.S(J.Parse(File.ReadAllText(Marker(root))),"product")!=Product)throw new OperationRefused("foreign_installation_preserved");
        }
        Directory.CreateDirectory(root);Policy(root).PathFor(root);
        if(!File.Exists(Marker(root)))J.Atomic(Marker(root),Encoding.UTF8.GetBytes(J.Text(J.Obj("product",Product))));
    }
    public static Dictionary<string,object> Install(string root,bool autorun,bool test,string state=null){
        root=Path.GetFullPath(root);if(test&&!File.Exists(Path.Combine(root,".@@lower@@-owned-install-test")))throw new OperationRefused("install_test_marker_required");
        // The explicit test marker is not a claim on an arbitrary nonempty root.
        if(test&&!File.Exists(Marker(root))){if(Directory.EnumerateFileSystemEntries(root).Any(p=>Path.GetFileName(p)!=".@@lower@@-owned-install-test"))throw new OperationRefused("foreign_test_install_preserved");J.Atomic(Marker(root),Encoding.UTF8.GetBytes(J.Text(J.Obj("product",Product))));}
        OwnRoot(root);string stage=Path.Combine(root,".staging-"+Guid.NewGuid().ToString("N"));var m=Extract(stage);int build=checked((int)J.N(m,"build",0));string version=Path.Combine(root,"versions",build.ToString());
        string preserved=null;bool replaced=false;
        try{
            var previous=J.Parse(File.ReadAllText(Marker(root)));
            if(J.N(previous,"current_build",0)>build)throw new OperationRefused("install_rollback");
            Policy(root).PathFor(version);Directory.CreateDirectory(Path.GetDirectoryName(version));
            if(Directory.Exists(version)){
                bool owned=J.N(previous,"current_build",0)==build&&J.S(previous,"current")==version;
                string old=Path.Combine(version,"package.json");
                if(!owned){try{var prior=J.Parse(File.ReadAllText(old));owned=J.S(prior,"product")==Product&&J.N(prior,"build",0)==build;}catch{}}
                if(!owned)throw new OperationRefused("foreign_installation_preserved");
                bool matches=File.Exists(old)&&File.ReadAllText(old)==J.Text(m);
                foreach(Dictionary<string,object> entry in (System.Collections.IEnumerable)m["files"]){string existing=Policy(root).PathFor(Path.Combine(version,J.S(entry,"path").Replace('/',Path.DirectorySeparatorChar)));if(!File.Exists(existing)||new FileInfo(existing).Length!=(long)J.N(entry,"size",-1)||J.Hash(File.ReadAllBytes(existing))!=J.S(entry,"sha256"))matches=false;}
                if(matches)Directory.Delete(stage,true);
                else{
                    // Preserve the complete damaged tree, including unmanaged files.
                    // Never follow a junction or delete an existing user file to repair.
                    var todo=new Stack<string>();todo.Push(version);while(todo.Count>0){string dir=todo.Pop();foreach(string item in Directory.EnumerateFileSystemEntries(dir)){Policy(root).PathFor(item);if((File.GetAttributes(item)&FileAttributes.Directory)!=0)todo.Push(item);}}
                    string recovery=Policy(root).PathFor(Path.Combine(root,"recovery"));Directory.CreateDirectory(recovery);
                    preserved=Path.Combine(recovery,build+"-"+Guid.NewGuid().ToString("N"));Directory.Move(version,preserved);
                    Directory.Move(stage,version);replaced=true;
                }
            }else{Directory.Move(stage,version);replaced=true;}
            string executable=Path.Combine(version,"@@stem@@Agent.exe");
            if(!File.Exists(executable))throw new OperationRefused("installed_executable_missing");
            if(!test)Register(root,version,autorun,state);
            J.Atomic(Marker(root),Encoding.UTF8.GetBytes(J.Text(J.Obj("product",Product,"current_build",build,"current",version,"state",state??""))));
            return J.Obj("installed",true,"build",build,"version",J.S(m,"version"),"executable",executable,"root",root,"test",test,"repaired",preserved!=null,"preserved_directory",preserved??"");
        }catch{
            if(preserved!=null)try{if(replaced&&Directory.Exists(version))Directory.Move(version,Path.Combine(root,"recovery","incomplete-"+Guid.NewGuid().ToString("N")));if(!Directory.Exists(version))Directory.Move(preserved,version);}catch{}
            try{if(Directory.Exists(stage))Directory.Delete(stage,true);}catch{}throw;
        }
    }
    internal static string ExistingState(string root){
        try{
            var marker=J.Parse(File.ReadAllText(Marker(root)));if(J.S(marker,"product")!=Product)return null;
            string saved=J.S(marker,"state");if(saved!="")return Path.GetFullPath(saved);
            using(var key=Registry.CurrentUser.OpenSubKey("Software\\Microsoft\\Windows\\CurrentVersion\\Run")){
                string command=key==null?null:key.GetValue("@@vendor@@@@stem@@Agent") as string;if(command==null)return null;
                string prefix="\""+Path.Combine(root,"versions")+"\\";if(!command.StartsWith(prefix,StringComparison.OrdinalIgnoreCase))return null;
                var match=System.Text.RegularExpressions.Regex.Match(command,@"^"+System.Text.RegularExpressions.Regex.Escape(prefix)+"[0-9]+\\\\@@stem@@Agent\\.exe\" --state (?:\"([^\"]+)\"|(\\S+))$");
                if(match.Success)return Path.GetFullPath(match.Groups[1].Success?match.Groups[1].Value:match.Groups[2].Value);
            }
        }catch{}return null;
    }
    internal static string StateArguments(string state){return String.IsNullOrEmpty(state)?"":"--state "+Jobs.Quote(Path.GetFullPath(state));}
    static void Register(string root,string version,bool autorun,string state){
        string exe=Path.Combine(version,"@@stem@@Agent.exe"),command=Jobs.Quote(exe);
        using(var key=Registry.CurrentUser.OpenSubKey(UninstallKey)){if(key!=null&&!(key.GetValue("InstallLocation") as string??"").Equals(root,StringComparison.OrdinalIgnoreCase))throw new OperationRefused("foreign_uninstaller_preserved");}
        using(var key=Registry.CurrentUser.OpenSubKey("Software\\Microsoft\\Windows\\CurrentVersion\\Run")){object value=key==null?null:key.GetValue("@@vendor@@@@stem@@Agent");if(value!=null&&(!(value is string)||!System.Text.RegularExpressions.Regex.IsMatch((string)value,"^\""+System.Text.RegularExpressions.Regex.Escape(Path.Combine(root,"versions")+"\\")+"[0-9]+\\\\@@stem@@Agent\\.exe\"(?:\\s|$)",System.Text.RegularExpressions.RegexOptions.IgnoreCase)))throw new OperationRefused("foreign_autorun_preserved");}
        const string runPath="Software\\Microsoft\\Windows\\CurrentVersion\\Run";
        string[] names={"DisplayName","Publisher","InstallLocation","DisplayIcon","UninstallString","NoModify","NoRepair"};
        var previous=Snapshot(UninstallKey,names);var priorRun=Snapshot(runPath,new[]{"@@vendor@@@@stem@@Agent"});
        try{using(var key=Registry.CurrentUser.CreateSubKey(UninstallKey)){
            key.SetValue("DisplayName","@@title@@");key.SetValue("Publisher","@@vendor@@");key.SetValue("InstallLocation",root);key.SetValue("DisplayIcon",exe);key.SetValue("UninstallString",command+" --uninstall");key.SetValue("NoModify",1);key.SetValue("NoRepair",1);
        }
        using(var key=Registry.CurrentUser.CreateSubKey(runPath)){if(autorun)key.SetValue("@@vendor@@@@stem@@Agent",command+(String.IsNullOrEmpty(state)?"":" "+StateArguments(state)));else key.DeleteValue("@@vendor@@@@stem@@Agent",false);}
        }catch{Restore(UninstallKey,names,previous);Restore(runPath,new[]{"@@vendor@@@@stem@@Agent"},priorRun);throw;}
        // Shortcut creation is optional under enterprise WSH policy. No existing
        // foreign shortcut is replaced; Apps & Features remains available.
        try{
            string dir=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Programs),"@@vendor@@");Directory.CreateDirectory(dir);string path=Path.Combine(dir,"@@title@@.lnk");
            dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));dynamic link=shell.CreateShortcut(path);string prior=(string)link.TargetPath;if(prior!=""&&!prior.StartsWith(root+"\\",StringComparison.OrdinalIgnoreCase))return;link.TargetPath=exe;link.Arguments=StateArguments(state);link.WorkingDirectory=version;link.IconLocation=exe;link.Save();
        }catch{}
    }
    static Dictionary<string,Tuple<object,RegistryValueKind>> Snapshot(string path,string[] names){
        var result=new Dictionary<string,Tuple<object,RegistryValueKind>>();using(var key=Registry.CurrentUser.OpenSubKey(path))if(key!=null)foreach(string name in names)if(key.GetValueNames().Contains(name))result[name]=Tuple.Create(key.GetValue(name,null,RegistryValueOptions.DoNotExpandEnvironmentNames),key.GetValueKind(name));return result;
    }
    static void Restore(string path,string[] names,Dictionary<string,Tuple<object,RegistryValueKind>> previous){
        try{using(var key=Registry.CurrentUser.CreateSubKey(path))foreach(string name in names){Tuple<object,RegistryValueKind> value;if(previous.TryGetValue(name,out value))key.SetValue(name,value.Item1,value.Item2);else key.DeleteValue(name,false);}}catch{}
    }
    public static int Run(string[] args){
        Application.EnableVisualStyles();Application.SetCompatibleTextRenderingDefault(false);
        if(args.Length==2&&args[0]=="--verify-payload"){
            var m=Extract(args[1]);File.WriteAllText(Path.Combine(args[1],"verification.json"),J.Text(J.Obj("verified",true,"build",m["build"],"files",((System.Collections.IEnumerable)m["files"]).Cast<object>().Count())));return 0;
        }
        if(args.Length==2&&args[0]=="--test-install"){
            var result=Install(args[1],false,true);File.WriteAllText(Path.Combine(args[1],"installation-proof.json"),J.Text(result));return 0;
        }
        var form=new Form {Icon=Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location),Text="Установка @@gen@@",ClientSize=new Size(420,220),StartPosition=FormStartPosition.CenterScreen,FormBorderStyle=FormBorderStyle.FixedDialog,MaximizeBox=false,MinimizeBox=false,Font=new Font("Segoe UI",10)};
        var title=new Label {Text="@@title@@ для Windows",Font=new Font("Segoe UI",13,FontStyle.Bold),Location=new Point(22,20),Size=new Size(376,30)};
        var note=new Label {Text="",Location=new Point(22,60),Size=new Size(376,96)};
        var install=new Button {Text="Установить",Location=new Point(246,170),Size=new Size(152,34)};form.Controls.AddRange(new Control[]{title,note,install});
        int stateIndex=Array.IndexOf(args,"--state");string selectedState=null;if(stateIndex>=0){if(stateIndex+1>=args.Length)throw new OperationRefused("update_state_missing");selectedState=Path.GetFullPath(args[stateIndex+1]);}
        if(selectedState==null)selectedState=ExistingState(Root);
        string installed=null;bool launched=false;install.Click+=async(s,e)=>{
            if(launched){form.Close();return;}
            if(installed!=null){install.Enabled=false;try{await LaunchAndConfirm(installed,selectedState);launched=true;note.Text="Установлено. Агент запущен.";install.Text="Готово";}catch(Exception error){note.Text=FriendlyError(error);if(!File.Exists(installed)){installed=null;install.Text="Восстановить файлы";}else install.Text="Повторить запуск";}finally{install.Enabled=true;}return;}
            install.Enabled=false;note.Text="Подготавливаю установку…";
            try{
                await StopForInstall();
                var result=await System.Threading.Tasks.Task.Run(()=>Install(Root,true,false,selectedState));installed=J.S(result,"executable");note.Text=J.B(result,"repaired")?"Файлы восстановлены. Настройки и прежняя копия сохранены.":"Установлено. Данные подключения сохранены.";install.Text="Запускаю агента…";await LaunchAndConfirm(installed,selectedState);launched=true;note.Text="Установлено. Агент запущен.";install.Text="Готово";install.Enabled=true;
            }catch(Exception error){note.Text=FriendlyError(error);if(installed!=null&&!File.Exists(installed)){installed=null;install.Text="Восстановить файлы";}else install.Text=installed==null?"Повторить установку":"Повторить запуск";install.Enabled=true;}
        };
        Application.Run(form);return 0;
    }
    static async System.Threading.Tasks.Task StopForInstall(){
        Dictionary<string,object> reply;
        try{
            var status=await LocalControl.Request("status");object details;double build=status.TryGetValue("details",out details)?J.N((Dictionary<string,object>)details,"build",0):0;
            reply=await LocalControl.Request(build>=22?"prepare_update":"prepare_exit");
            int pid=checked((int)J.N(reply,"pid",0));using(var process=Process.GetProcessById(pid)){
                if(!J.B(reply,"ok")){
                    string image=NativeIdentity.Image(pid),versions=Path.Combine(Root,"versions")+"\\";
                    if(!image.StartsWith(versions,StringComparison.OrdinalIgnoreCase)||!Path.GetFileName(image).Equals("@@stem@@Agent.exe",StringComparison.OrdinalIgnoreCase))throw new OperationRefused("agent_update_identity");
                    // Older clients have no cancellation endpoint. Retire only their
                    // same-user/session process and directly owned command children.
                    foreach(var child in Process.GetProcesses())using(child)try{if(child.Id!=pid&&NativeIdentity.Parent(child.Id)==pid&&child.StartTime>=process.StartTime){BrowserIdentity.SameUserSession(child.Id);child.Kill();}}catch{}
                    if(!process.HasExited)process.Kill();
                }
                if(!process.WaitForExit(5000))throw new OperationRefused("agent_exit_pending");
            }
        }catch(ArgumentException){if(AgentMutexExists())throw;}catch(TimeoutException){if(AgentMutexExists())throw new OperationRefused("agent_exit_unconfirmed");}catch(IOException){if(AgentMutexExists())throw new OperationRefused("agent_exit_unconfirmed");}
    }
    static async System.Threading.Tasks.Task LaunchAndConfirm(string installed,string state){
        if(!File.Exists(installed))throw new OperationRefused("installed_executable_missing");
        using(var process=Process.Start(new ProcessStartInfo(installed,StateArguments(state)){UseShellExecute=true})){
            for(int attempt=0;attempt<6;attempt++){
                try{var reply=await LocalControl.Request("status");object details;if(J.B(reply,"ok")&&reply.TryGetValue("details",out details)&&J.N((Dictionary<string,object>)details,"build",0)==Program.Build)return;}catch{}
                if(process!=null&&process.HasExited&&process.ExitCode!=0)break;
                await System.Threading.Tasks.Task.Delay(500);
            }
        }
        throw new OperationRefused("agent_launch_unconfirmed");
    }
    internal static string FriendlyError(Exception error){
        string code=error.Message;
        if(code=="agent_busy"||code=="agent_exit_pending"||code=="agent_exit_unconfirmed")return "Windows пока не подтвердила завершение старого агента. Нажмите «Повторить установку».";
        if(code=="agent_launch_unconfirmed")return "Файлы установлены, но агент не подтвердил запуск. Нажмите «Повторить запуск». При повторении проверьте журнал защиты или сообщите @@dat@@.";
        if(code=="install_rollback")return "Уже установлена более новая версия. Этот установщик её не заменит.";
        if(code=="installed_executable_missing")return "Файл программы отсутствует. Повторите установку; если файл снова исчезнет, проверьте журнал защиты.";
        if(code=="foreign_installation_preserved"||code=="foreign_uninstaller_preserved"||code=="foreign_autorun_preserved")return "Обнаружены посторонние настройки установки. Они сохранены. Обратитесь к @@dat@@ для проверки.";
        if(error is UnauthorizedAccessException)return "Windows запретила доступ к файлам. Настройки сохранены. Проверьте журнал защиты или сообщите @@dat@@.";
        return "Установка не завершена. Настройки сохранены. Повторите попытку; при повторении ошибки сообщите @@dat@@ код: "+error.GetType().Name;
    }
    internal static bool AgentMutexExists(){try{using(var m=System.Threading.Mutex.OpenExisting("Local\\@@vendor@@.@@stem@@Agent."+System.Security.Principal.WindowsIdentity.GetCurrent().User.Value))return true;}catch(System.Threading.WaitHandleCannotBeOpenedException){return false;}}
}
}

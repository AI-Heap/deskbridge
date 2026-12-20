using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Collections.Generic;

namespace @@stem@@Windows {
public static class SelfTests {
    static int checks;
    static void Check(bool value,string label){if(!value)throw new Exception("self_test_failed:"+label);checks++;}
    static void Refuse(Action action,string label){try{action();}catch{checks++;return;}throw new Exception("self_test_did_not_refuse:"+label);}
    public static int Run(string output) {
        Directory.CreateDirectory(output);string root=Path.Combine(output,"isolated-"+Guid.NewGuid().ToString("N"));Directory.CreateDirectory(root);
        try{
            var store=new Store(Path.Combine(root,"state"));var value=J.Obj("token","synthetic-not-a-real-token","n",5);
            store.Put("test",value);Check(J.S(store.Get("test"),"token")=="synthetic-not-a-real-token","dpapi_roundtrip");
            Check(!Encoding.UTF8.GetString(File.ReadAllBytes(Path.Combine(store.Root,"test.dpapi"))).Contains("synthetic-not-a-real-token"),"not_plaintext");
            store.Put("test",J.Obj("replacement",true));Check(J.B(store.Get("test"),"replacement"),"atomic_replace");
            string unicode="\u0420\u0430\u0438\u0441\u0430 \ud83d\ude42";
            Check(J.S(J.Parse(J.Text(J.Obj("text",unicode))),"text")==unicode,"unicode_json_roundtrip");
            var config=Config.Read(J.Obj("device_id","fixture","token","fixture","endpoints",new[]{"@@server@@"},"workspace",root,"allowed_roots",new[]{root}));
            Check(config.PathFor("hello.txt")==Path.Combine(root,"hello.txt"),"relative_path");
            Check(config.PathFor(Path.Combine(root,"new","file"))==Path.Combine(root,"new","file"),"new_ancestor");
            Refuse(()=>config.PathFor("..\\outside"),"root_escape");
            Refuse(()=>config.PathFor(root+"-evil\\file"),"root_prefix");
            Refuse(()=>config.PathFor("hello.txt:secret"),"alternate_stream");
            Refuse(()=>config.PathFor("\\\\server\\share\\file"),"unc_path");
            Refuse(()=>Config.Read(J.Obj("device_id","fixture","token","fixture","endpoints",new[]{"http://example.test"},"workspace",root,"allowed_roots",new[]{root})),"https_only");
            Refuse(()=>J.N(J.Obj("n",true),"n",0),"boolean_number");
            var journal=new Journal(store);journal.Record("fixture-unknown","started",J.Obj());
            var reopened=new Journal(store);Check(J.S(reopened.Get("fixture-unknown"),"state")=="started","unknown_persisted");
            journal.Record("fixture-finished","completed",J.Obj("ok",true));journal.Ack("fixture-finished");
            reopened=new Journal(store);Check(J.S(reopened.Get("fixture-finished"),"state")=="completed"&&J.B(reopened.Get("fixture-finished"),"acknowledged"),"ack_tombstone");
            Check(((Dictionary<string,object>)reopened.Get("fixture-finished")["result"]).Count==0,"ack_compacts_sensitive_output");
            string large=new string('x',2200000);journal.Record("large-a","completed",J.Obj("data",large));journal.Record("large-b","completed",J.Obj("data",large));
            reopened=new Journal(store);Check(J.S((Dictionary<string,object>)reopened.Get("large-b")["result"],"data").Length==large.Length,"separate_large_durable_results");
            Check(new FileInfo(Path.Combine(store.Root,"journal.dpapi")).Length<10000,"small_tombstone_index");journal.Ack("large-a");journal.Ack("large-b");
            using(var wire=new MemoryStream()){
                BrowserWire.Write(wire,J.Obj("v",1,"type","hello","value",unicode)).GetAwaiter().GetResult();wire.Position=0;
                Check(J.S(BrowserWire.Read(wire).GetAwaiter().GetResult(),"value")==unicode,"native_browser_binary_utf8_frame");
            }
            Refuse(()=>BrowserWire.Read(new MemoryStream(new byte[]{1,0})).GetAwaiter().GetResult(),"native_browser_partial_header");
            Refuse(()=>BrowserWire.Read(new MemoryStream(BitConverter.GetBytes(BrowserWire.MaxFrame+1))).GetAwaiter().GetResult(),"native_browser_size_before_allocation");
            using(var wrong=new MemoryStream()){
                BrowserWire.Write(wrong,J.Obj("v",2,"type","hello")).GetAwaiter().GetResult();wrong.Position=0;
                Refuse(()=>BrowserWire.Read(wrong).GetAwaiter().GetResult(),"native_browser_protocol_version");
            }
            Check(BrowserWire.NativeHost(new[]{"chrome-extension://wrong/"}).GetAwaiter().GetResult()==2,"native_browser_foreign_origin_before_ipc");
            Check(BrowserWire.NativeHost(new[]{BrowserWire.Origin,"--parent-window=bad"}).GetAwaiter().GetResult()==2,"native_browser_invalid_parent_window_before_ipc");
            Check(NativeIdentity.Parent(System.Diagnostics.Process.GetCurrentProcess().Id)>0,"native_readonly_parent_lookup");
            Check(NativeIdentity.Image(System.Diagnostics.Process.GetCurrentProcess().Id).Equals(BrowserIdentity.OwnImage,StringComparison.OrdinalIgnoreCase),"native_readonly_image_lookup");
            Check(BrowserIdentity.CatalogCommand(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"cmd.exe")),"native_catalog_signed_system_launcher");
            Check(WindowsRelease.PinBits()>=2048,"embedded_windows_update_pin");
            var release=J.Obj("platform","windows-x64","version","0.1.0-preview.1","build",42,"size",5,"sha256",J.Hash(Encoding.ASCII.GetBytes("first")),"minimum_windows_build",17763,"url","@@server@@/updates/windows/@@stem@@Agent-0.1.0-preview.1-42-Setup.exe");
            using(var rsa=new System.Security.Cryptography.RSACryptoServiceProvider(2048)){
                rsa.PersistKeyInCsp=false;byte[] signed=Encoding.UTF8.GetBytes(J.Text(release));byte[] signature=rsa.SignData(signed,System.Security.Cryptography.CryptoConfig.MapNameToOID("SHA256"));
                byte[] envelope=Encoding.UTF8.GetBytes(J.Text(J.Obj("payload",Convert.ToBase64String(signed),"signature",Convert.ToBase64String(signature))));
                Check(WindowsRelease.VerifyWith(envelope,rsa).Build==42,"windows_update_signature");
                byte[] other=Encoding.UTF8.GetBytes(J.Text(J.Obj("payload",Convert.ToBase64String(Encoding.UTF8.GetBytes("{}")),"signature",Convert.ToBase64String(signature))));
                Refuse(()=>WindowsRelease.VerifyWith(other,rsa),"windows_update_tamper");
            }
            var valid=WindowsRelease.Shape(release);string updateFile=Path.Combine(root,"update-fixture.bin");File.WriteAllBytes(updateFile,Encoding.ASCII.GetBytes("first"));valid.FileMatches(updateFile);Check(true,"windows_package_hash_valid");
            File.WriteAllBytes(updateFile,Encoding.ASCII.GetBytes("other"));Refuse(()=>valid.FileMatches(updateFile),"windows_package_hash_tamper");
            File.WriteAllBytes(updateFile,new byte[1]);Refuse(()=>valid.FileMatches(updateFile),"windows_package_size_tamper");
            Refuse(()=>WindowsRelease.HighWater(valid,43,44),"windows_update_rollback");
            release["platform"]="macos";Refuse(()=>WindowsRelease.Shape(release),"windows_update_cross_platform");release["platform"]="windows-x64";
            release["url"]="https://example.invalid/Setup.exe";Refuse(()=>WindowsRelease.Shape(release),"windows_update_foreign_url");release["url"]=valid.Url;
            Check(ConPty.StartupSize==112,"win64_extended_startup_layout");
            Refuse(()=>new ConPty(root,0,0),"pty_invalid_geometry_before_spawn");
            System.Diagnostics.Process ownedTerminal;
            using(var pty=new ConPty(root,100,30)){
                ownedTerminal=System.Diagnostics.Process.GetProcessById((int)pty.Pid);Check(ownedTerminal.Handle!=IntPtr.Zero,"pty_process_identity_handle");
                byte[] bytes=new byte[32768];var outputText=new StringBuilder();bool answered=false;
                var deadline=System.Diagnostics.Stopwatch.StartNew();
                while(deadline.Elapsed.TotalSeconds<4){int n=pty.Read(bytes);if(n<0)break;if(n>0)outputText.Append(Encoding.UTF8.GetString(bytes,0,n));
                    if(!answered&&outputText.ToString().Contains("\u001b[6n")){pty.Write(Encoding.ASCII.GetBytes("\u001b[1;1R")).GetAwaiter().GetResult();answered=true;}
                    if(outputText.ToString().Contains(">"))break;System.Threading.Thread.Sleep(20);
                }
                pty.Resize(120,40);pty.Write(Encoding.ASCII.GetBytes("echo @@upper@@_PTY_OK>pty-effect.txt\r\n")).GetAwaiter().GetResult();
                deadline.Restart();while(deadline.Elapsed.TotalSeconds<5&&!File.Exists(Path.Combine(root,"pty-effect.txt"))){int n=pty.Read(bytes);if(n>0)outputText.Append(Encoding.UTF8.GetString(bytes,0,n));System.Threading.Thread.Sleep(20);}
                Check(File.Exists(Path.Combine(root,"pty-effect.txt"))&&File.ReadAllText(Path.Combine(root,"pty-effect.txt")).Trim()=="@@upper@@_PTY_OK","native_pty_execution_and_resize");
                Check(outputText.Length>0,"native_pty_output");
            }
            Check(ownedTerminal.WaitForExit(3000),"pty_local_close_terminates_contained_process");ownedTerminal.Dispose();
            string zoneFile=Path.Combine(root,"zone-fixture.exe");File.WriteAllText(zoneFile,"fixture");
            WindowsReleaseNetwork.MarkInternetZone(zoneFile,"@@server@@/updates/windows/fixture");
            Check(File.ReadAllText(zoneFile)=="fixture","internet_zone_preserves_file");
            Check(Jobs.Quote("")=="\"\"","empty_argv");Check(Jobs.Quote("a b")=="\"a b\"","space_argv");Check(Jobs.Quote("x y\\")=="\"x y\\\\\"","trailing_backslash");
            var jobs=new Jobs(config);string path=Path.Combine(root,"chunk.txt");string payload=Convert.ToBase64String(Encoding.UTF8.GetBytes("first"));
            jobs.Execute(J.Obj("op","file_write","path",path,"mode","create","offset",0,"data",payload)).GetAwaiter().GetResult();
            jobs.Execute(J.Obj("op","file_write","path",path,"mode","append","offset",0,"data",payload)).GetAwaiter().GetResult();
            Check(File.ReadAllText(path)=="first","idempotent_append");
            Refuse(()=>jobs.Execute(J.Obj("op","file_write","path",path,"mode","append","offset",0,"data",Convert.ToBase64String(Encoding.UTF8.GetBytes("other")))).GetAwaiter().GetResult(),"conflicting_chunk");
            Refuse(()=>jobs.Execute(J.Obj("op","file_write","path",path,"mode","create","offset",0,"data",payload)).GetAwaiter().GetResult(),"exclusive_create");
            var read=jobs.Execute(J.Obj("op","file_read","path",path,"offset",1,"length",3)).GetAwaiter().GetResult();
            Check(Encoding.UTF8.GetString(Convert.FromBase64String(J.S(read,"data")))=="irs","bounded_read");
            var stat=jobs.Execute(J.Obj("op","file_stat","path",path)).GetAwaiter().GetResult();Check(J.S(stat,"sha256")==J.Hash(Encoding.UTF8.GetBytes("first")),"hash");
            Refuse(()=>jobs.Execute(J.Obj("op","file_read","path",path,"offset",-1,"length",3)).GetAwaiter().GetResult(),"negative_offset");
            var command=jobs.Execute(J.Obj("op","exec","argv",new[]{Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"cmd.exe"),"/d","/c","echo @@upper@@_EXEC_OK"},"cwd",root,"timeout",10)).GetAwaiter().GetResult();
            Check(Convert.ToInt32(command["exit_code"])==0&&J.S(command,"stdout").Contains("@@upper@@_EXEC_OK"),"native_exec_pipe_drain");
            var cancellable=new Jobs(config);string pidFile=Path.Combine(root,"update-child.pid");
            string cancellationCode="[IO.File]::WriteAllText('"+pidFile.Replace("'","''")+"',[string]$PID);Start-Sleep -Seconds 20";
            var cancellationTask=cancellable.Execute(J.Obj("op","exec","argv",new[]{Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"WindowsPowerShell","v1.0","powershell.exe"),"-NoProfile","-NonInteractive","-EncodedCommand",Convert.ToBase64String(Encoding.Unicode.GetBytes(cancellationCode))},"cwd",root,"timeout",30));
            var startupClock=System.Diagnostics.Stopwatch.StartNew();while(!File.Exists(pidFile)&&startupClock.Elapsed.TotalSeconds<5)System.Threading.Thread.Sleep(20);
            Check(File.Exists(pidFile),"update_owned_command_started");
            using(var owned=System.Diagnostics.Process.GetProcessById(Int32.Parse(File.ReadAllText(pidFile)))){
                cancellable.StopForUpdate();bool cancelled=false;
                try{cancellationTask.GetAwaiter().GetResult();}catch(OperationCanceledException){cancelled=true;}
                Check(cancelled&&owned.WaitForExit(2000),"update_cancels_owned_command");
            }
            string ps="[Console]::OutputEncoding=New-Object System.Text.UTF8Encoding; [Console]::Write([char]::ConvertFromUtf32(128578))";
            string encoded=Convert.ToBase64String(Encoding.Unicode.GetBytes(ps));
            var utf8=jobs.Execute(J.Obj("op","exec","argv",new[]{Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"WindowsPowerShell","v1.0","powershell.exe"),"-NoProfile","-NonInteractive","-EncodedCommand",encoded},"cwd",root,"timeout",10)).GetAwaiter().GetResult();
            Check(Convert.ToInt32(utf8["exit_code"])==0&&J.S(utf8,"stdout")=="\ud83d\ude42","native_utf8_pipe");
            string flood=Convert.ToBase64String(Encoding.Unicode.GetBytes("while($true){[Console]::Write(('x'*4096));Start-Sleep -Milliseconds 1}"));
            var clock=System.Diagnostics.Stopwatch.StartNew();bool timedOut=false;
            try{jobs.Execute(J.Obj("op","exec","argv",new[]{Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"WindowsPowerShell","v1.0","powershell.exe"),"-NoProfile","-NonInteractive","-EncodedCommand",flood},"cwd",root,"timeout",1)).GetAwaiter().GetResult();}catch(TimeoutException){timedOut=true;}
            Check(timedOut&&clock.Elapsed.TotalSeconds<10,"flooding_child_timeout");
            File.WriteAllText(Path.Combine(output,"self-test.json"),J.Text(J.Obj("passed",checks,"failed",0,"version",Program.Version,"platform",Environment.OSVersion.VersionString)));
            return 0;
        } catch(Exception e){File.WriteAllText(Path.Combine(output,"self-test-error.txt"),e.ToString());return 1;}
        finally{try{Directory.Delete(root,true);}catch{}}
    }
}
}

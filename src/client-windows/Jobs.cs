using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Diagnostics;
using System.Threading.Tasks;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace @@stem@@Windows {
public sealed class Jobs {
    readonly Config config;readonly object processGate=new object();readonly HashSet<Process> processes=new HashSet<Process>();volatile bool stopping;
    public void StopForUpdate(){lock(processGate){stopping=true;foreach(var process in processes)try{if(!process.HasExited)process.Kill();}catch{}}}
    public Jobs(Config config){this.config=config;}
    // CommandLineToArgvW quoting, not cmd.exe interpolation. Shell syntax requires an explicit shell executable.
    public static string Quote(string value) {
        if(value.Length>0&&!value.Any(c=>Char.IsWhiteSpace(c)||c=='"'))return value;
        var s=new StringBuilder("\"");int slash=0;
        foreach(char c in value){if(c=='\\'){slash++;continue;}if(c=='"'){s.Append('\\',slash*2+1);s.Append('"');slash=0;continue;}s.Append('\\',slash);slash=0;s.Append(c);}
        s.Append('\\',slash*2);s.Append('"');return s.ToString();
    }
    public async Task<Dictionary<string,object>> Execute(Dictionary<string,object> p) {
        string op=J.S(p,"op");
        if(op=="info")return J.Obj("platform","windows","version",Program.Version,"os",Environment.OSVersion.VersionString,"architecture",Environment.Is64BitOperatingSystem?"x64":"x86","user",Environment.UserName,"workspace",config.Workspace);
        if(op=="file_stat") {
            string path=config.PathFor(J.S(p,"path"));var info=new FileInfo(path);
            using(var f=File.OpenRead(path))using(var sha=System.Security.Cryptography.SHA256.Create())return J.Obj("size",info.Length,"sha256",BitConverter.ToString(sha.ComputeHash(f)).Replace("-","").ToLowerInvariant());
        }
        if(op=="file_read") {
            string path=config.PathFor(J.S(p,"path"));long offset=checked((long)J.N(p,"offset",0));int count=checked((int)J.N(p,"length",262144));
            if(offset<0||count<0||count>1048576)throw new InvalidDataException("invalid_chunk");
            using(var f=File.OpenRead(path)){if(offset>f.Length)throw new InvalidDataException("invalid_offset");f.Position=offset;byte[] data=new byte[count];int n=f.Read(data,0,count);return J.Obj("data",Convert.ToBase64String(data,0,n),"offset",offset,"eof",f.Position==f.Length);}
        }
        if(op=="file_write") {
            string path=config.PathFor(J.S(p,"path"));byte[] data=Convert.FromBase64String(J.S(p,"data"));string mode=J.S(p,"mode");long offset=checked((long)J.N(p,"offset",0));
            if(data.Length>1048576||offset<0||!(mode=="create"||mode=="append"))throw new InvalidDataException("invalid_chunk");
            if(mode=="create"&&offset!=0)throw new InvalidDataException("invalid_offset");
            Directory.CreateDirectory(Path.GetDirectoryName(path));config.PathFor(path);
            using(var f=new FileStream(path,mode=="create"?FileMode.CreateNew:FileMode.Open,FileAccess.ReadWrite,FileShare.None)) {
                if(mode=="append"&&offset<f.Length){if(offset+data.Length>f.Length)throw new InvalidDataException("offset_mismatch");f.Position=offset;byte[] old=new byte[data.Length];int n=f.Read(old,0,old.Length);if(n!=old.Length||!old.SequenceEqual(data))throw new InvalidDataException("chunk_conflict");}
                else {if(f.Length!=offset)throw new InvalidDataException("offset_mismatch");f.Position=offset;f.Write(data,0,data.Length);f.Flush(true);}
                return J.Obj("size",f.Length);
            }
        }
        if(op=="exec")return await Exec(p);
        throw new InvalidDataException("unsupported_operation:"+op);
    }
    async Task<Dictionary<string,object>> Exec(Dictionary<string,object> p) {
        object v;if(!p.TryGetValue("argv",out v))throw new InvalidDataException("missing_argv");
        string[] args=((System.Collections.IEnumerable)v).Cast<object>().Select(Convert.ToString).ToArray();
        if(args.Length==0||!Path.IsPathRooted(args[0]))throw new InvalidDataException("absolute_executable_required");
        string cwd=config.PathFor(J.S(p,"cwd",config.Workspace));
        int timeout=checked((int)J.N(p,"timeout",60));if(timeout<1||timeout>600)throw new InvalidDataException("invalid_timeout");
        var si=new ProcessStartInfo(args[0],String.Join(" ",args.Skip(1).Select(Quote))){WorkingDirectory=cwd,UseShellExecute=false,CreateNoWindow=true,RedirectStandardOutput=true,RedirectStandardError=true,RedirectStandardInput=true};
        using(var process=new Process {StartInfo=si}) {
            lock(processGate){if(stopping)throw new OperationCanceledException("interrupted_for_update");if(!process.Start())throw new IOException("process_start_failed");processes.Add(process);}
            try{process.StandardInput.Close();
            var stdout=new PipeCapture(process.StandardOutput);var stderr=new PipeCapture(process.StandardError);
            bool ended=await Task.Run(()=>process.WaitForExit(timeout*1000));
            if(!ended){try{process.Kill();}catch{}stdout.Close();stderr.Close();throw new TimeoutException("execution_timeout_outcome_unknown");}
            if(stopping)throw new OperationCanceledException("interrupted_for_update");
            // A deliberately detached GUI child may retain inherited pipe handles.
            // Primary-process exit must not wait indefinitely for that child's EOF.
            var drain=Task.WhenAll(stdout.Done,stderr.Done);
            bool cut=await Task.WhenAny(drain,Task.Delay(2000))!=drain;
            if(cut){stdout.Close();stderr.Close();await Task.WhenAny(drain,Task.Delay(500));}
            return J.Obj("exit_code",process.ExitCode,"stdout",stdout.Text,"stderr",stderr.Text,"truncated",cut||stdout.Truncated||stderr.Truncated);
            }finally{lock(processGate)processes.Remove(process);}
        }
    }
    sealed class PipeCapture {
        readonly StreamReader reader;readonly StringBuilder text=new StringBuilder();readonly object gate=new object();
        volatile bool stopping;
        [DllImport("kernel32.dll",SetLastError=true)]static extern bool PeekNamedPipe(IntPtr pipe,IntPtr buffer,uint size,IntPtr read,out uint available,IntPtr left);
        [DllImport("kernel32.dll",SetLastError=true)]static extern bool ReadFile(IntPtr pipe,byte[] buffer,uint size,out uint read,IntPtr overlapped);
        public readonly Task Done;public bool Truncated;
        public string Text {get{lock(gate)return text.ToString();}}
        public PipeCapture(StreamReader reader){this.reader=reader;Done=Task.Run(()=>Read());}
        public void Close(){stopping=true;}
        async Task Read(){
            try{
                var file=reader.BaseStream as FileStream;if(file==null)throw new IOException("unsupported_process_pipe");
                byte[] bytes=new byte[4096];char[] chars=new char[Encoding.UTF8.GetMaxCharCount(4096)];var decoder=Encoding.UTF8.GetDecoder();
                while(!stopping){
                    uint available;if(!PeekNamedPipe(file.SafeFileHandle.DangerousGetHandle(),IntPtr.Zero,0,IntPtr.Zero,out available,IntPtr.Zero))break;
                    if(available==0){await Task.Delay(20);continue;}
                    // This is the only reader; bytes already buffered cannot be
                    // consumed elsewhere, so this read cannot wait for child EOF.
                    uint n;if(!ReadFile(file.SafeFileHandle.DangerousGetHandle(),bytes,Math.Min((uint)bytes.Length,available),out n,IntPtr.Zero)){Truncated=true;break;}if(n==0)break;
                    int count=decoder.GetChars(bytes,0,(int)n,chars,0,false);
                    lock(gate){int keep=Math.Min(count,262144-text.Length);if(keep>0)text.Append(chars,0,keep);if(keep<count)Truncated=true;}
                }
                if(stopping)Truncated=true;
            }
            catch(ObjectDisposedException){Truncated=true;}catch(IOException){Truncated=true;}
            finally{reader.Dispose();}
        }
    }
}
}

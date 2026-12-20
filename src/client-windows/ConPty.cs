using System;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using System.Runtime.InteropServices;

namespace @@stem@@Windows {
// Independent terminal, not the owner's console and not GUI keyboard input.
// Win10 1809+ ConPTY; absent API / job containment failure refuses, no fake PTY.
public sealed class ConPty : IDisposable {
    [StructLayout(LayoutKind.Sequential)]struct Coord {public short x,y;}
    [StructLayout(LayoutKind.Sequential)]struct Startup {public uint cb;public IntPtr reserved,desktop,title;public uint x,y,w,h,cx,cy,fill,flags;public ushort show,bytes;public IntPtr extra,input,output,error;}
    [StructLayout(LayoutKind.Sequential)]struct StartupEx {public Startup startup;public IntPtr attributes;}
    [StructLayout(LayoutKind.Sequential)]struct ProcessInfo {public IntPtr process,thread;public uint pid,tid;}
    [StructLayout(LayoutKind.Sequential)]struct BasicLimit {public long processTime,jobTime;public uint flags;public UIntPtr min,max;public uint active;public UIntPtr affinity;public uint priority,scheduling;}
    [StructLayout(LayoutKind.Sequential)]struct Counters {public ulong a,b,c,d,e,f;}
    [StructLayout(LayoutKind.Sequential)]struct JobLimit {public BasicLimit basic;public Counters io;public UIntPtr process,job,peakProcess,peakJob;}
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool CreatePipe(out IntPtr read,out IntPtr write,IntPtr security,uint size);
    [DllImport("kernel32.dll")]static extern int CreatePseudoConsole(Coord size,IntPtr input,IntPtr output,uint flags,out IntPtr console);
    [DllImport("kernel32.dll")]static extern int ResizePseudoConsole(IntPtr console,Coord size);
    [DllImport("kernel32.dll")]static extern void ClosePseudoConsole(IntPtr console);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool InitializeProcThreadAttributeList(IntPtr list,int count,uint flags,ref IntPtr size);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool UpdateProcThreadAttribute(IntPtr list,uint flags,IntPtr key,IntPtr value,IntPtr size,IntPtr previous,IntPtr returned);
    [DllImport("kernel32.dll")]static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern bool CreateProcess(string app,StringBuilder command,IntPtr processSecurity,IntPtr threadSecurity,bool inherit,uint flags,IntPtr env,string cwd,ref StartupEx startup,out ProcessInfo process);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode)]static extern IntPtr CreateJobObject(IntPtr security,string name);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool SetInformationJobObject(IntPtr job,int kind,ref JobLimit info,uint size);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
    [DllImport("kernel32.dll")]static extern bool TerminateProcess(IntPtr process,uint code);
    [DllImport("kernel32.dll")]static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll")]static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll")]static extern IntPtr OpenThread(uint access,bool inherit,uint id);
    [DllImport("kernel32.dll")]static extern bool CancelSynchronousIo(IntPtr thread);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool PeekNamedPipe(IntPtr pipe,IntPtr buffer,uint count,IntPtr read,out uint available,IntPtr left);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool ReadFile(IntPtr pipe,byte[] data,uint count,out uint read,IntPtr overlapped);
    [DllImport("kernel32.dll",SetLastError=true)]static extern bool WriteFile(IntPtr pipe,IntPtr data,uint count,out uint written,IntPtr overlapped);
    readonly object gate=new object();IntPtr input,output,console,job,writerThread;bool closed;int resizes;public uint Pid;
    public static int StartupSize {get{return Marshal.SizeOf(typeof(StartupEx));}}
    public ConPty(string cwd,int cols,int rows) {
        IntPtr inputRead=IntPtr.Zero,outputWrite=IntPtr.Zero,list=IntPtr.Zero;bool initialized=false;ProcessInfo p=new ProcessInfo();
        try{
            Coord size=Size(cols,rows);
            if(!CreatePipe(out inputRead,out input,IntPtr.Zero,0)||!CreatePipe(out output,out outputWrite,IntPtr.Zero,0))throw new IOException("pty_pipes");
            if(CreatePseudoConsole(size,inputRead,outputWrite,0,out console)!=0)throw new IOException("pty_create");
            job=CreateJobObject(IntPtr.Zero,null);var limit=new JobLimit {basic=new BasicLimit {flags=0x2000}};
            if(job==IntPtr.Zero||!SetInformationJobObject(job,9,ref limit,(uint)Marshal.SizeOf(typeof(JobLimit))))throw new IOException("pty_job_containment");
            IntPtr count=IntPtr.Zero;InitializeProcThreadAttributeList(IntPtr.Zero,1,0,ref count);
            if(count==IntPtr.Zero||count.ToInt64()>65536)throw new IOException("pty_attribute_size");list=Marshal.AllocHGlobal(count);
            if(!InitializeProcThreadAttributeList(list,1,0,ref count))throw new IOException("pty_attributes");initialized=true;
            if(!UpdateProcThreadAttribute(list,0,new IntPtr(0x20016),console,new IntPtr(IntPtr.Size),IntPtr.Zero,IntPtr.Zero))throw new IOException("pty_attribute");
            var startup=new StartupEx {startup=new Startup {cb=(uint)StartupSize},attributes=list};string executable=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),"cmd.exe");
            if(!CreateProcess(executable,new StringBuilder(Jobs.Quote(executable)+" /d"),IntPtr.Zero,IntPtr.Zero,false,0x80004,IntPtr.Zero,cwd,ref startup,out p))throw new IOException("pty_process");
            // No user code runs before its whole process tree is contained.
            if(!AssignProcessToJobObject(job,p.process))throw new IOException("pty_containment_failed");
            Pid=p.pid;if(ResumeThread(p.thread)==UInt32.MaxValue)throw new IOException("pty_resume");
        }catch{if(p.process!=IntPtr.Zero)TerminateProcess(p.process,1);Dispose();throw;}
        finally{
            if(p.thread!=IntPtr.Zero)CloseHandle(p.thread);if(p.process!=IntPtr.Zero)CloseHandle(p.process);
            if(initialized)DeleteProcThreadAttributeList(list);if(list!=IntPtr.Zero)Marshal.FreeHGlobal(list);
            if(inputRead!=IntPtr.Zero)CloseHandle(inputRead);if(outputWrite!=IntPtr.Zero)CloseHandle(outputWrite);
        }
    }
    static Coord Size(int cols,int rows){if(cols<20||cols>500||rows<5||rows>200)throw new OperationRefused("invalid_terminal_size");return new Coord {x=(short)cols,y=(short)rows};}
    public void Resize(int cols,int rows){
        var size=Size(cols,rows);IntPtr h;lock(gate){if(closed)throw new IOException("pty_closed");resizes++;h=console;}
        // The output reader must remain independent while ConPTY resizes.
        try{if(ResizePseudoConsole(h,size)!=0)throw new IOException("pty_resize");}
        finally{IntPtr old=IntPtr.Zero;lock(gate){resizes--;if(closed&&resizes==0){old=console;console=IntPtr.Zero;}}CloseConsole(old);}
    }
    public int Read(byte[] data){lock(gate){if(closed)return -1;uint available;if(!PeekNamedPipe(output,IntPtr.Zero,0,IntPtr.Zero,out available,IntPtr.Zero))return -1;if(available==0)return 0;uint read;if(!ReadFile(output,data,Math.Min((uint)data.Length,available),out read,IntPtr.Zero))return -1;return (int)read;}}
    public Task Write(byte[] data){return Task.Run(()=>{
        IntPtr handle,thread=OpenThread(1,false,GetCurrentThreadId());if(thread==IntPtr.Zero)throw new IOException("pty_writer_cancellation_unavailable");
        lock(gate){if(closed||writerThread!=IntPtr.Zero){CloseHandle(thread);throw new IOException("pty_writer_closed_or_busy");}writerThread=thread;handle=input;}
        GCHandle pinned=GCHandle.Alloc(data,GCHandleType.Pinned);
        try{int offset=0;while(offset<data.Length){uint count;if(!WriteFile(handle,IntPtr.Add(pinned.AddrOfPinnedObject(),offset),(uint)(data.Length-offset),out count,IntPtr.Zero)||count==0)throw new IOException("pty_write");offset+=(int)count;}}
        finally{pinned.Free();lock(gate){writerThread=IntPtr.Zero;CloseHandle(thread);if(closed&&input!=IntPtr.Zero){CloseHandle(input);input=IntPtr.Zero;}}}
    });}
    public void Dispose(){
        IntPtr old;
        lock(gate){if(closed)return;closed=true;
            if(job!=IntPtr.Zero){CloseHandle(job);job=IntPtr.Zero;}
            if(writerThread!=IntPtr.Zero)CancelSynchronousIo(writerThread);else if(input!=IntPtr.Zero){CloseHandle(input);input=IntPtr.Zero;}
            // Close the output channel BEFORE ClosePseudoConsole. Older Windows
            // may otherwise wait forever for a reader while closing the HPCON.
            if(output!=IntPtr.Zero){CloseHandle(output);output=IntPtr.Zero;}
            old=resizes==0?console:IntPtr.Zero;if(resizes==0)console=IntPtr.Zero;
        }
        CloseConsole(old);
    }
    static void CloseConsole(IntPtr value){if(value!=IntPtr.Zero)Task.Run(()=>{try{ClosePseudoConsole(value);}catch{}});}
}
}

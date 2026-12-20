using System;
using System.IO;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace @@stem@@Windows {
public static class NativeIdentity {
    [StructLayout(LayoutKind.Sequential)]struct Basic {public IntPtr reserved,peb,a,b,pid,parent;}
    [DllImport("ntdll.dll")]static extern int NtQueryInformationProcess(IntPtr process,int kind,out Basic info,int size,out int returned);
    [DllImport("kernel32.dll",SetLastError=true)]public static extern IntPtr OpenProcess(uint access,bool inherit,int pid);
    [DllImport("kernel32.dll")]public static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]static extern bool QueryFullProcessImageName(IntPtr process,uint flags,StringBuilder name,ref uint size);
    public static int Parent(int pid){IntPtr h=OpenProcess(0x1400,false,pid);if(h==IntPtr.Zero)throw new OperationRefused("parent_query_access");try{Basic info;int n;if(NtQueryInformationProcess(h,0,out info,Marshal.SizeOf(typeof(Basic)),out n)!=0)throw new OperationRefused("parent_identity_unavailable");return checked((int)info.parent.ToInt64());}finally{CloseHandle(h);}}
    public static string Image(int pid){IntPtr h=OpenProcess(0x1000,false,pid);if(h==IntPtr.Zero)throw new OperationRefused("image_query_access");try{var name=new StringBuilder(32768);uint size=(uint)name.Capacity;if(!QueryFullProcessImageName(h,0,name,ref size))throw new OperationRefused("image_identity_unavailable");return name.ToString();}finally{CloseHandle(h);}}
    public static void RequireOwnParent(){
        using(var self=Process.GetCurrentProcess())using(var parent=Process.GetProcessById(Parent(self.Id))){
            if(parent.SessionId!=self.SessionId||parent.StartTime>self.StartTime||!String.Equals(Image(parent.Id),Image(self.Id),StringComparison.OrdinalIgnoreCase))throw new OperationRefused("native_parent_mismatch");
        }
    }
}
}

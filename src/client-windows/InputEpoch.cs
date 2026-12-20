using System;
using System.Runtime.InteropServices;

namespace @@stem@@Windows {
// No key/coordinate values are stored. Observe invalidation only while a model
// desktop session owns authority; every event is passed through unchanged.
public sealed class InputEpoch : IDisposable {
    delegate IntPtr Hook(int code,IntPtr message,IntPtr data);
    [DllImport("user32.dll",SetLastError=true)]static extern IntPtr SetWindowsHookEx(int id,Hook hook,IntPtr module,uint thread);
    [DllImport("user32.dll")]static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")]static extern IntPtr CallNextHookEx(IntPtr hook,int code,IntPtr message,IntPtr data);
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode)]static extern IntPtr GetModuleHandle(string name);
    readonly Hook callback;readonly Action invalidate;IntPtr keyboard,mouse;
    public int Value;
    public InputEpoch(Action invalidate) {
        this.invalidate=invalidate;callback=Receive;
        keyboard=SetWindowsHookEx(13,callback,GetModuleHandle(null),0);
        mouse=SetWindowsHookEx(14,callback,GetModuleHandle(null),0);
        if(keyboard==IntPtr.Zero||mouse==IntPtr.Zero){Dispose();throw new OperationRefused("input_observation_unavailable");}
    }
    IntPtr Receive(int code,IntPtr message,IntPtr data) {
        // Pure pointer movement need not invalidate a background window ref.
        if(code>=0&&message.ToInt64()!=0x0200){unchecked{Value++;}invalidate();}
        return CallNextHookEx(IntPtr.Zero,code,message,data);
    }
    public void Dispose(){if(keyboard!=IntPtr.Zero){UnhookWindowsHookEx(keyboard);keyboard=IntPtr.Zero;}if(mouse!=IntPtr.Zero){UnhookWindowsHookEx(mouse);mouse=IntPtr.Zero;}}
}
}

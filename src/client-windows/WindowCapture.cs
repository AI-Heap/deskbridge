using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Drawing;
using System.Drawing.Imaging;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Collections.Generic;

namespace @@stem@@Windows {
// PrintWindow can block inside a provider. Only a bounded, read-only child uses
// it; the GUI stays responsive and checks authority again before returning data.
public static class WindowCapture {
    // One bounded model screenshot; no human stream or shared-input mode.
    public static string Primary(Rectangle bounds,int maxWidth){
        if(!Win.Interactive)throw new OperationRefused("screen_unavailable");
        if(bounds.Width<1||bounds.Height<1||bounds.Width>8192||bounds.Height>8192||(long)bounds.Width*bounds.Height>34000000)throw new OperationRefused("screen_bounds_unsupported");
        using(var source=new Bitmap(bounds.Width,bounds.Height,PixelFormat.Format24bppRgb)){
            using(var g=Graphics.FromImage(source))g.CopyFromScreen(bounds.Location,Point.Empty,bounds.Size,CopyPixelOperation.SourceCopy);
            if(!Win.Interactive)throw new OperationRefused("screen_unavailable");
            int w=Math.Min(Math.Max(640,Math.Min(1600,maxWidth)),bounds.Width),h=Math.Max(1,w*bounds.Height/bounds.Width);
            using(var scaled=new Bitmap(source,w,h))using(var data=new MemoryStream())using(var p=new EncoderParameters(1)){
                p.Param[0]=new EncoderParameter(System.Drawing.Imaging.Encoder.Quality,65L);
                scaled.Save(data,ImageCodecInfo.GetImageEncoders().First(e=>e.FormatID==ImageFormat.Jpeg.Guid),p);
                if(data.Length>1500000)throw new OperationRefused("frame_too_large");return Convert.ToBase64String(data.ToArray());
            }
        }
    }
    [StructLayout(LayoutKind.Sequential)]struct Rect {public int left,top,right,bottom;}
    [DllImport("user32.dll")]static extern bool GetWindowRect(IntPtr h,out Rect rect);
    [DllImport("user32.dll")]static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")]static extern bool PrintWindow(IntPtr h,IntPtr dc,uint flags);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)]static extern int GetClassName(IntPtr h,StringBuilder text,int size);
    static Rect Bounds(IntPtr window){
        var cls=new StringBuilder(256);GetClassName(window,cls,cls.Capacity);
        if(!cls.ToString().StartsWith("WindowsForms10.Window.",StringComparison.OrdinalIgnoreCase))throw new OperationRefused("independent_window_capture_profile_unsupported");
        Rect r;if(!Win.Interactive||IsIconic(window)||!GetWindowRect(window,out r))throw new OperationRefused("window_capture_unavailable");
        int w=r.right-r.left,h=r.bottom-r.top;if(w<1||h<1||w>8192||h>8192||(long)w*h>24000000)throw new OperationRefused("window_capture_bounds");return r;
    }
    public static Dictionary<string,object> Capture(IntPtr window,int pid,long start,int requested,string privateRoot){
        string directory=Path.Combine(privateRoot,Guid.NewGuid().ToString("N"));Directory.CreateDirectory(directory);
        var before=Bounds(window);string executable=Process.GetCurrentProcess().MainModule.FileName;
        var args=new[]{"--window-capture-helper",window.ToInt64().ToString(),pid.ToString(),start.ToString(),requested.ToString(),directory};
        try{
            using(var worker=new Process {StartInfo=new ProcessStartInfo(executable,String.Join(" ",args.Select(Jobs.Quote))){UseShellExecute=false,CreateNoWindow=true,RedirectStandardInput=true}}){
                if(!worker.Start())throw new OperationRefused("window_capture_worker_unavailable");worker.StandardInput.Close();
                if(!worker.WaitForExit(2500)){try{worker.Kill();worker.WaitForExit(500);}catch{}throw new OperationRefused("window_capture_worker_timed_out");}
                if(worker.ExitCode!=0)throw new OperationRefused("window_capture_profile_failed");
            }
            var after=Bounds(window);if(before.left!=after.left||before.top!=after.top||before.right!=after.right||before.bottom!=after.bottom)throw new OperationRefused("window_capture_changed");
            var metadata=J.Parse(File.ReadAllText(Path.Combine(directory,"image.json")));byte[] image=File.ReadAllBytes(Path.Combine(directory,"image.jpg"));if(image.Length>1500000)throw new OperationRefused("window_image_too_large");metadata["image_base64"]=Convert.ToBase64String(image);return metadata;
        }finally{try{Directory.Delete(directory,true);}catch{}}
    }
    public static int Helper(string[] args){
        try{
            if(args.Length!=6)return 2;NativeIdentity.RequireOwnParent();
            IntPtr window=new IntPtr(Int64.Parse(args[1]));int pid=Int32.Parse(args[2]);long start=Int64.Parse(args[3]);int requested=Int32.Parse(args[4]);string directory=Path.GetFullPath(args[5]);
            uint owner;Win.GetWindowThreadProcessId(window,out owner);if(owner!=pid)return 3;
            using(var target=Process.GetProcessById(pid)){if(target.StartTime.ToUniversalTime().Ticks!=start)return 3;}
            Rect r=Bounds(window);int w=r.right-r.left,h=r.bottom-r.top;
            using(var source=new Bitmap(w,h,PixelFormat.Format24bppRgb)){
                using(var g=Graphics.FromImage(source)){
                    g.Clear(Color.Black);IntPtr dc=g.GetHdc();try{if(!PrintWindow(window,dc,2))return 4;}finally{g.ReleaseHdc(dc);}
                }
                // A successful Win32 return with no pixels is not a successful capture.
                bool pixels=false;for(int y=0;y<h&&!pixels;y+=Math.Max(1,h/20))for(int x=0;x<w;x+=Math.Max(1,w/20)){Color c=source.GetPixel(x,y);if(c.R+c.G+c.B>15){pixels=true;break;}}if(!pixels)return 5;
                int width=Math.Min(w,Math.Max(640,Math.Min(1600,requested))),height=Math.Max(1,width*h/w);
                using(var scaled=new Bitmap(source,width,height))using(var file=new FileStream(Path.Combine(directory,"image.jpg"),FileMode.CreateNew))using(var p=new EncoderParameters(1)){
                    p.Param[0]=new EncoderParameter(System.Drawing.Imaging.Encoder.Quality,65L);scaled.Save(file,ImageCodecInfo.GetImageEncoders().First(e=>e.FormatID==ImageFormat.Jpeg.Guid),p);
                }
                var metadata=J.Obj("mime_type","image/jpeg","image_width",width,"image_height",height,"capture_method","qualified_window_print_worker","coordinate_scope","pinned_window","display_origin",J.Obj("x",r.left,"y",r.top),"display_size",J.Obj("width",w,"height",h));
                File.WriteAllText(Path.Combine(directory,"image.json"),J.Text(metadata));
            }return 0;
        }catch{return 1;}
    }
}
}

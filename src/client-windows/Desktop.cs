using System;
using System.Linq;
using System.Text;
using System.Drawing;
using System.Windows.Forms;
using System.Windows.Automation;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading.Tasks;

namespace @@stem@@Windows {
public sealed class CursorForm : Form {
    public string Activity="Думаю";
    protected override bool ShowWithoutActivation {get{return true;}}
    protected override CreateParams CreateParams {get{var p=base.CreateParams;p.ExStyle|=0x08000000|0x00000020|0x00000080;return p;}}
    public CursorForm(){FormBorderStyle=FormBorderStyle.None;ShowInTaskbar=false;TopMost=true;BackColor=Color.Magenta;TransparencyKey=Color.Magenta;Size=new Size(165,57);DoubleBuffered=true;}
    protected override void OnPaint(PaintEventArgs e){
        base.OnPaint(e);e.Graphics.SmoothingMode=System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        Point[] arrow={new Point(3,3),new Point(3,26),new Point(10,20),new Point(16,32),new Point(21,29),new Point(15,18),new Point(25,18)};
        using(var p=new SolidBrush(Color.FromArgb(40,174,232)))e.Graphics.FillPolygon(p,arrow);
        using(var p=new Pen(Color.White,1.5f))e.Graphics.DrawPolygon(p,arrow);
        using(var b=new SolidBrush(Color.FromArgb(35,42,54)))e.Graphics.FillRectangle(b,28,8,133,43);
        using(var f=new Font("Segoe UI",9,FontStyle.Bold))e.Graphics.DrawString("@@short@@",f,Brushes.White,34,10);
        using(var f=new Font("Segoe UI",8))e.Graphics.DrawString(Activity,f,Brushes.LightCyan,34,28);
    }
}

public static class Win {
    [DllImport("user32.dll")]public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")]public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")]public static extern uint GetWindowThreadProcessId(IntPtr h,out uint process);
    [DllImport("user32.dll")]public static extern IntPtr GetAncestor(IntPtr h,uint flags);
    [DllImport("user32.dll")]public static extern bool IsWindowUnicode(IntPtr h);
    [DllImport("user32.dll")]public static extern bool IsChild(IntPtr parent,IntPtr child);
    [DllImport("user32.dll",SetLastError=true)]public static extern IntPtr OpenInputDesktop(uint flags,bool inherit,uint access);
    [DllImport("user32.dll")]public static extern bool CloseDesktop(IntPtr h);
    [DllImport("user32.dll",CharSet=CharSet.Unicode)]static extern bool GetUserObjectInformation(IntPtr h,int index,StringBuilder value,int count,out int needed);
    [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)]public static extern IntPtr SendMessageTimeout(IntPtr h,uint msg,IntPtr w,IntPtr l,uint flags,uint timeout,out IntPtr result);
    [DllImport("user32.dll",EntryPoint="SendMessageTimeoutW",CharSet=CharSet.Unicode,SetLastError=true)]public static extern IntPtr SendTextMessageTimeout(IntPtr h,uint msg,IntPtr w,string text,uint flags,uint timeout,out IntPtr result);
    public static bool Interactive {
        get{IntPtr h=OpenInputDesktop(0,false,1);if(h==IntPtr.Zero)return false;
            try{var text=new StringBuilder(256);int n;return GetUserObjectInformation(h,2,text,512,out n)&&text.ToString()=="Default";}
            finally{CloseDesktop(h);}}
    }
}

public sealed class Desktop : IDisposable {
    readonly CursorForm cursor=new CursorForm();readonly Timer timer=new Timer {Interval=250};
    string session,scope="desktop";IntPtr window,observedForeground;Process process;long startTicks;DateTime started,lastAction;int idle=600;bool observed,background;
    InputEpoch inputEpoch;
    public Func<int,bool> ConnectionCurrent;int sessionConnection;
    public string CaptureRoot;
    Dictionary<string,Tuple<AutomationElement,string,System.Windows.Rect>> refs=new Dictionary<string,Tuple<AutomationElement,string,System.Windows.Rect>>();
    bool operationBusy;
    public Action Changed;public Action<string> BrowserRevoked;public int BrowserSessionCount;
    public string Session {get{return session;}}
    public bool Active {get{return session!=null;}}
    public Desktop(){timer.Tick+=(s,e)=>{try{if(Active&&(!Win.Interactive||!Win.IsWindow(window)||process.HasExited||(DateTime.UtcNow-lastAction).TotalSeconds>idle||(DateTime.UtcNow-started).TotalMinutes>30))Stop();}catch{Stop();}};timer.Start();}
    public void Dispose(){Stop();timer.Dispose();cursor.Dispose();}
    public void Stop(){string old=session;bool browser=scope=="browser";session=null;refs.Clear();observed=false;cursor.Hide();if(inputEpoch!=null){inputEpoch.Dispose();inputEpoch=null;}if(browser&&old!=null&&BrowserRevoked!=null)BrowserRevoked(old);if(Changed!=null)Changed();}
    public void ValidateBrowserTarget(BrowserParent target,int connection){
        if(Active||operationBusy||!Win.Interactive||ConnectionCurrent!=null&&!ConnectionCurrent(connection))throw new OperationRefused("browser_native_authority_unavailable");
        BrowserIdentity.SameUserSession(target.Pid);
        using(var owner=Process.GetProcessById(target.Pid)){
            if(owner.HasExited||owner.StartTime.ToUniversalTime().Ticks!=target.StartTicks||!String.Equals(NativeIdentity.Image(target.Pid),target.Path,StringComparison.OrdinalIgnoreCase))throw new OperationRefused("browser_process_identity_changed");
            IntPtr handle=owner.MainWindowHandle;uint pid;Win.GetWindowThreadProcessId(handle,out pid);
            if(handle==IntPtr.Zero||!Win.IsWindow(handle)||pid!=target.Pid)throw new OperationRefused("browser_window_unavailable");
        }
    }
    public Dictionary<string,object> StartBrowser(int pid,long expectedStart,int connection){
        if(Active||BrowserSessionCount>0||operationBusy||!Win.Interactive||ConnectionCurrent!=null&&!ConnectionCurrent(connection))throw new OperationRefused("browser_native_authority_unavailable");
        process=Process.GetProcessById(pid);if(process.StartTime.ToUniversalTime().Ticks!=expectedStart)throw new OperationRefused("browser_process_identity_changed");window=process.MainWindowHandle;uint owner;Win.GetWindowThreadProcessId(window,out owner);
        if(window==IntPtr.Zero||!Win.IsWindow(window)||owner!=pid)throw new OperationRefused("browser_window_unavailable");
        startTicks=process.StartTime.ToUniversalTime().Ticks;scope="browser";session=Guid.NewGuid().ToString();sessionConnection=connection;
        started=lastAction=DateTime.UtcNow;idle=600;observed=false;background=true;if(Changed!=null)Changed();return Status();
    }
    public void CheckBrowser(string id){if(scope!="browser")throw new OperationRefused("browser_scope_required");Check(id,false);}
    void Check(string id,bool input){
        if(!Active||session!=id||(ConnectionCurrent!=null&&!ConnectionCurrent(sessionConnection))||!Win.Interactive||!Win.IsWindow(window)||process.HasExited||process.StartTime.ToUniversalTime().Ticks!=startTicks)throw new OperationRefused("authority_ended");
        uint pid;Win.GetWindowThreadProcessId(window,out pid);if(pid!=process.Id)throw new OperationRefused("window_identity_changed");
        if(input&&(!observed||Win.GetForegroundWindow()!=observedForeground||(!background&&Win.GetForegroundWindow()!=window))){observed=false;refs.Clear();throw new OperationRefused("fresh_target_observation_required");}
        lastAction=DateTime.UtcNow;
    }
    Dictionary<string,object> Status(){return J.Obj("active",Active||BrowserSessionCount>0,"browserSessionCount",BrowserSessionCount,"session",session??"","scope",Active?scope:(BrowserSessionCount>0?"browser":"none"),"screen_overlay",Active&&scope=="desktop","physical_cursor_control",false,"independent_mouse",false,"background_ref_input",true,"background",Active&&background,"foreground_window",Win.GetForegroundWindow().ToInt64(),"screen_capture",true,"capture_scope","primary_display_or_qualified_window","activity",Active?(scope=="browser"?"браузер":"думаю"):"завершено","idle_timeout_seconds",idle,"presentation_point",J.Obj("x",cursor.Left,"y",cursor.Top));}
    public Dictionary<string,object> Execute(Dictionary<string,object> p,int connection) {
        if(ConnectionCurrent!=null&&!ConnectionCurrent(connection))throw new OperationRefused("connection_authority_ended");
        string op=J.S(p,"op");
        if(op=="computer_status")return Status();
        if(op=="computer_stop"){if(!Active||session!=J.S(p,"session"))throw new OperationRefused("wrong_session");Stop();return Status();}
        if(Active&&scope=="browser"&&op!="computer_think")throw new OperationRefused("browser_scope_only");
        if(operationBusy)throw new OperationRefused("desktop_operation_in_progress");
        operationBusy=true;try{return ExecuteCore(p,connection);}finally{operationBusy=false;}
    }
    public async Task<Dictionary<string,object>> Screenshot(Dictionary<string,object> p,int connection){
        if(ConnectionCurrent!=null&&!ConnectionCurrent(connection))throw new OperationRefused("connection_authority_ended");
        if(scope=="browser")throw new OperationRefused("desktop_scope_required");
        if(operationBusy)throw new OperationRefused("desktop_operation_in_progress");string id=J.S(p,"session");Check(id,false);operationBusy=true;
        try{
            int width=checked((int)J.N(p,"width",1280));Dictionary<string,object> image;
            if(J.B(p,"window_only")){
                IntPtr selected=window;int pid=process.Id;long ticks=startTicks;string root=CaptureRoot;
                if(String.IsNullOrEmpty(root))throw new OperationRefused("capture_state_unavailable");
                image=await Task.Run(()=>WindowCapture.Capture(selected,pid,ticks,width,root));
            }else{
                if(p.ContainsKey("display")&&J.N(p,"display",0)!=0)throw new OperationRefused("only_primary_display_supported");
                var b=Screen.PrimaryScreen.Bounds;int w=Math.Min(b.Width,Math.Max(640,Math.Min(1600,width)));
                string data=await Task.Run(()=>WindowCapture.Primary(b,width));
                image=J.Obj("image_base64",data,"mime_type","image/jpeg","image_width",w,"image_height",Math.Max(1,w*b.Height/b.Width),"capture_method","primary_display_gdi","coordinate_scope","desktop","display_origin",J.Obj("x",b.Left,"y",b.Top),"display_size",J.Obj("width",b.Width,"height",b.Height));
            }
            Check(id,false);return image;
        }finally{operationBusy=false;}
    }
    Dictionary<string,object> ExecuteCore(Dictionary<string,object> p,int connection) {
        string op=J.S(p,"op"),id=J.S(p,"session");
        if(op=="computer_status")return Status();
        if(op=="computer_start") {
            if(Active||BrowserSessionCount>0||!Win.Interactive)throw new OperationRefused("desktop_busy_or_locked");
            if(!J.B(p,"alternatives_checked")||J.S(p,"reason").Length==0)throw new OperationRefused("gui_rationale_required");
            string app=J.S(p,"app");
            process=app.StartsWith("pid:",StringComparison.Ordinal)?Process.GetProcessById(Int32.Parse(app.Substring(4))):Process.GetProcesses().FirstOrDefault(x=>{try{return x.MainWindowHandle!=IntPtr.Zero&&(x.ProcessName.Equals(app,StringComparison.OrdinalIgnoreCase)||x.MainWindowTitle.Equals(app,StringComparison.Ordinal));}catch{return false;}});
            if(process==null)throw new OperationRefused("app_not_running");
            if(process.Id==Process.GetCurrentProcess().Id)throw new OperationRefused("self_control_not_supported");
            window=process.MainWindowHandle;
            if(p.ContainsKey("window_id")){double number=J.N(p,"window_id",0);if(number<=0||number>UInt32.MaxValue||number!=Math.Floor(number))throw new OperationRefused("invalid_window_identity");window=new IntPtr((long)number);}
            uint owner;Win.GetWindowThreadProcessId(window,out owner);
            if(window==IntPtr.Zero||!Win.IsWindow(window)||owner!=process.Id||Win.GetAncestor(window,2)!=window)throw new OperationRefused("window_identity_mismatch");
            startTicks=process.StartTime.ToUniversalTime().Ticks;scope="desktop";background=J.B(p,"background");
            if(!background)Win.SetForegroundWindow(window);
            session=Guid.NewGuid().ToString();sessionConnection=connection;started=lastAction=DateTime.UtcNow;idle=600;observed=false;
            try{inputEpoch=new InputEpoch(()=>{observed=false;refs.Clear();});cursor.StartPosition=FormStartPosition.Manual;cursor.Location=new Point(Screen.PrimaryScreen.WorkingArea.Left+100,Screen.PrimaryScreen.WorkingArea.Top+100);cursor.Show();cursor.Invalidate();Check(session,false);if(Changed!=null)Changed();return Status();}catch{Stop();throw;}
        }
        // Revocation must work even after the recipient window/process is gone.
        if(op=="computer_stop"){if(!Active||session!=id)throw new OperationRefused("wrong_session");Stop();return Status();}
        Check(id,false);
        if(op=="computer_think"){idle=checked((int)J.N(p,"seconds",600));if(idle<1||idle>1800)throw new OperationRefused("invalid_lease");cursor.Activity="Думаю";cursor.Invalidate();return Status();}
        if(op=="computer_inspect"||op=="computer_observe") {
            refs.Clear();string snapshot=Guid.NewGuid().ToString("N").Substring(0,8);int count=0,limit=Math.Min(300,Math.Max(20,(int)J.N(p,"limit",160)));int epoch=inputEpoch.Value;
            var tree=Read(AutomationElement.FromHandle(window),snapshot,ref count,limit,0);
            Check(id,false);if(inputEpoch.Value!=epoch){refs.Clear();throw new OperationRefused("input_changed_during_observation");}
            observedForeground=Win.GetForegroundWindow();observed=background||observedForeground==window;
            return J.Obj("app",process.ProcessName,"pid",process.Id,"window_identity",window.ToInt64().ToString(),"snapshot",snapshot,"tree",tree,"truncated",count>=limit);
        }
        if(op=="computer_move") {
            int x=checked((int)J.N(p,"x",0)),y=checked((int)J.N(p,"y",0));
            var area=Screen.FromPoint(new Point(x,y)).Bounds;x=Math.Max(area.Left,Math.Min(area.Right-cursor.Width,x));y=Math.Max(area.Top,Math.Min(area.Bottom-cursor.Height,y));
            cursor.Location=new Point(x,y);cursor.Invalidate();return Status();
        }
        Check(id,true);
        if(op=="computer_click") {
            AutomationElement element=Reference(J.S(p,"ref"));
            if(element.Current.ProcessId!=process.Id||!Inside(element))throw new OperationRefused("element_outside_window");
            var box=element.Current.BoundingRectangle;
            if(!box.IsEmpty)cursor.Location=new Point((int)(box.Left+box.Width/2),(int)(box.Top+box.Height/2));
            // UIA Invoke on the STA presentation thread can block indefinitely
            // inside another process' provider. Qualified native button profiles
            // instead receive one bounded, addressed BM_CLICK, never global HID.
            int native=element.Current.NativeWindowHandle;string cls=element.Current.ClassName;
            if(native==0||!(cls.Equals("Button",StringComparison.OrdinalIgnoreCase)||cls.StartsWith("WindowsForms10.BUTTON.",StringComparison.OrdinalIgnoreCase)))throw new OperationRefused("independent_button_profile_unsupported");
            uint owner;Win.GetWindowThreadProcessId(new IntPtr(native),out owner);
            if(owner!=process.Id||!Win.IsChild(window,new IntPtr(native)))throw new OperationRefused("button_outside_window");
            Check(id,true);IntPtr clicked;
            if(Win.SendMessageTimeout(new IntPtr(native),0x00F5,IntPtr.Zero,IntPtr.Zero,2,1000,out clicked)==IntPtr.Zero)throw new TimeoutException("addressed_click_outcome_unknown");
            observed=false;refs.Clear();cursor.Invalidate();return J.Obj("submitted",true,"verify_effect",true);
        }
        if(op=="computer_type"||op=="computer_key")return AddressedText(op,p);
        if(op=="computer_scroll") {
            var focused=AutomationElement.FocusedElement;object pattern;
            if(focused==null||!Inside(focused)||!focused.TryGetCurrentPattern(ScrollPattern.Pattern,out pattern))throw new OperationRefused("independent_scroll_unsupported");
            ((ScrollPattern)pattern).Scroll(ScrollAmount.NoAmount,J.N(p,"lines",0)<0?ScrollAmount.SmallIncrement:ScrollAmount.SmallDecrement);return J.Obj("submitted",true,"verify_effect",true);
        }
        throw new OperationRefused("unsupported_independent_operation:"+op);
    }
    bool Inside(AutomationElement item) {
        for(int i=0;item!=null&&i<80;i++,item=TreeWalker.ControlViewWalker.GetParent(item))if(item.Current.NativeWindowHandle==window.ToInt32())return true;return false;
    }
    AutomationElement Reference(string key) {
        Tuple<AutomationElement,string,System.Windows.Rect> record;
        if(!refs.TryGetValue(key,out record))throw new OperationRefused("fresh_element_ref_required");
        var current=record.Item1.Current;
        if(current.ProcessId!=process.Id||!current.IsEnabled||current.Name!=record.Item2||current.BoundingRectangle!=record.Item3||!Inside(record.Item1))throw new OperationRefused("stale_element_ref");
        Check(session,true);return record.Item1;
    }
    Dictionary<string,object> AddressedText(string op,Dictionary<string,object> p) {
        AutomationElement item;string reference=J.S(p,"ref");
        if(reference!=""){item=Reference(reference);}
        else {if(Win.GetForegroundWindow()!=window)throw new OperationRefused("explicit_background_text_ref_required");item=AutomationElement.FocusedElement;}
        if(item==null||item.Current.ProcessId!=process.Id||!Inside(item)||item.Current.IsPassword)throw new OperationRefused("no_safe_focused_field");
        int h=item.Current.NativeWindowHandle;if(h==0)throw new OperationRefused("independent_text_target_unavailable");
        IntPtr handle=new IntPtr(h),result;uint targetPid;Win.GetWindowThreadProcessId(handle,out targetPid);if(targetPid!=process.Id)throw new OperationRefused("wrong_text_target");
        if(handle!=window&&!Win.IsChild(window,handle))throw new OperationRefused("text_target_outside_window");
        string nativeClass=item.Current.ClassName;
        bool edit=nativeClass.Equals("Edit",StringComparison.OrdinalIgnoreCase)||nativeClass.StartsWith("WindowsForms10.EDIT.",StringComparison.OrdinalIgnoreCase)||nativeClass.StartsWith("RichEdit",StringComparison.OrdinalIgnoreCase);
        if(!edit||!Win.IsWindowUnicode(handle))throw new OperationRefused("independent_edit_profile_unsupported");
        if(op=="computer_key"&&(J.S(p,"key")=="ctrl+a"||J.S(p,"key")=="cmd+a")) {
            if(Win.SendMessageTimeout(handle,0x00B1,IntPtr.Zero,new IntPtr(-1),2,1000,out result)==IntPtr.Zero)throw new TimeoutException("selection_outcome_unknown");
            observed=false;refs.Clear();return J.Obj("submitted",true,"verify_effect",true);
        }
        if(op=="computer_type") {
            string text=J.S(p,"text");if(text.Length>65536||text.Contains("\0"))throw new OperationRefused("invalid_text");
            for(int i=0;i<text.Length;i++){if(Char.IsHighSurrogate(text[i])){if(i+1>=text.Length||!Char.IsLowSurrogate(text[++i]))throw new OperationRefused("invalid_utf16");}else if(Char.IsLowSurrogate(text[i]))throw new OperationRefused("invalid_utf16");}
            Check(session,true);
            // A single Unicode EM_REPLACESEL preserves scalar pairs and uses
            // the target edit control's selection, not global keyboard state.
            if(Win.SendTextMessageTimeout(handle,0x00C2,new IntPtr(1),text,2,1000,out result)==IntPtr.Zero)throw new TimeoutException("addressed_text_outcome_unknown");
        }else {
            string key=J.S(p,"key").ToLowerInvariant();var keys=new Dictionary<string,int>{{"return",13},{"enter",13},{"tab",9},{"backspace",8},{"delete",46},{"left",37},{"right",39},{"up",38},{"down",40},{"home",36},{"end",35},{"escape",27}};
            int vk;if(!keys.TryGetValue(key,out vk))throw new OperationRefused("independent_shortcut_unsupported");
            if(Win.SendMessageTimeout(handle,0x0100,new IntPtr(vk),IntPtr.Zero,2,1000,out result)==IntPtr.Zero)throw new TimeoutException("addressed_key_outcome_unknown");
            Win.SendMessageTimeout(handle,0x0101,new IntPtr(vk),IntPtr.Zero,2,1000,out result);
        }
        observed=false;refs.Clear();return J.Obj("submitted",true,"verify_effect",true);
    }
    Dictionary<string,object> Read(AutomationElement item,string snapshot,ref int count,int limit,int depth) {
        if(depth>=10||count>=limit)return J.Obj("truncated",true);count++;
        var cur=item.Current;var d=J.Obj("role",cur.ControlType.ProgrammaticName,"title",cur.Name,"enabled",cur.IsEnabled);
        object pattern;if(!cur.IsPassword&&item.TryGetCurrentPattern(ValuePattern.Pattern,out pattern))d["value"]=((ValuePattern)pattern).Current.Value;
        else if(!cur.IsPassword&&(cur.ControlType==ControlType.Edit||cur.ControlType==ControlType.Document)&&item.TryGetCurrentPattern(TextPattern.Pattern,out pattern))d["value"]=((TextPattern)pattern).DocumentRange.GetText(300);
        bool invoke=item.TryGetCurrentPattern(InvokePattern.Pattern,out pattern);
        bool text=!cur.IsPassword&&(cur.ControlType==ControlType.Edit||cur.ControlType==ControlType.Document);
        if(invoke||text){string reference="@"+snapshot+":e"+count;refs[reference]=Tuple.Create(item,cur.Name,cur.BoundingRectangle);d["ref"]=reference;d["actions"]=invoke?new[]{"Invoke"}:new[]{"addressed_text"};}
        var children=new List<object>();var child=TreeWalker.ControlViewWalker.GetFirstChild(item);
        while(child!=null&&count<limit){children.Add(Read(child,snapshot,ref count,limit,depth+1));child=TreeWalker.ControlViewWalker.GetNextSibling(child);}if(children.Count>0)d["children"]=children.ToArray();return d;
    }
}
}

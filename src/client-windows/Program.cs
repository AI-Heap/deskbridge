using System;
using System.IO;
using System.Drawing;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;
using System.Collections.Generic;

namespace @@stem@@Windows {
public static class Program {
    public const string Version="0.1.3";public const int Build=24;
    static string Arg(string[] args,string key,string fallback){int n=Array.IndexOf(args,key);return n>=0&&n+1<args.Length?args[n+1]:fallback;}
    [STAThread] public static int Main(string[] args) {
        ServicePointManager.SecurityProtocol=SecurityProtocolType.Tls12;
        string state=Arg(args,"--state",Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"@@vendor@@","@@name@@"));
        try {
            if(args.Length>0&&args[0]=="--window-capture-helper")return WindowCapture.Helper(args);
            if(args.Length>0&&args[0].StartsWith("chrome-extension://",StringComparison.Ordinal))return BrowserWire.NativeHost(args).GetAwaiter().GetResult();
            if(args.Contains("--self-test"))return SelfTests.Run(Arg(args,"--self-test",state));
            if(args.Length>0&&args[0]=="--uninstall-worker")return WindowsUninstall.Worker(args);
            if(args.Length>0&&(args[0]=="--uninstall"||args[0]=="--test-uninstall"))return WindowsUninstall.Run(args);
            if(WindowsInstall.HasPayload)return WindowsInstall.Run(args);
            if(args.Contains("--activate-file")) {
                string file=Arg(args,"--activate-file","");var store=new Store(state);
                Enrollment.Activate(store,File.ReadAllText(file)).GetAwaiter().GetResult();File.Delete(file);return 0;
            }
            bool created;using(var singleton=new Mutex(true,"Local\\@@vendor@@.@@stem@@Agent."+System.Security.Principal.WindowsIdentity.GetCurrent().User.Value,out created)) {
                if(!created)return 0;
                Application.EnableVisualStyles();Application.SetCompatibleTextRenderingDefault(false);
                using(var app=new AgentContext(new Store(state)))Application.Run(app);
            }
            return 0;
        } catch(Exception e){
            // Never include auth/config contents or exception URI/message in diagnostics.
            try{Directory.CreateDirectory(state);File.WriteAllText(Path.Combine(state,"startup-error.txt"),e.GetType().FullName);}catch{}
            if(args.Length==0||args[0]=="--state")StartupError(e);
            return 1;
        }
    }
    [System.Runtime.InteropServices.DllImport("user32.dll",CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
    static extern int MessageBoxW(IntPtr owner,string text,string title,uint flags);
    static void StartupError(Exception error){
        // Native dialog still works when the managed GUI failed to initialize.
        try{MessageBoxW(IntPtr.Zero,"Не удалось запустить @@acc@@ Агент. Повторите установку. Если окно установщика тоже не появляется, проверьте журнал защиты Windows или сообщите @@dat@@. Код: "+error.GetType().Name,"@@title@@: ошибка запуска",0x10|0x10000);}catch{}
    }

}

public sealed class AgentContext : ApplicationContext {
    readonly Store store;readonly Form dispatcher=new Form();readonly Desktop desktop=new Desktop();
    readonly NotifyIcon tray=new NotifyIcon();readonly ToolStripMenuItem status=new ToolStripMenuItem("Подключение…");
    Icon baseIcon,badgeIcon;
    [System.Runtime.InteropServices.DllImport("user32.dll")]static extern bool DestroyIcon(IntPtr icon);
    readonly ToolStripMenuItem stop=new ToolStripMenuItem("Остановить управление экраном");
    Transport transport;Config config;Jobs jobs;Streams streams;BrowserBroker browser;WindowsUpdater updater;LocalControl control;bool exiting,maintenance,shutdownRequested;
    public AgentContext(Store store) {
        this.store=store;desktop.CaptureRoot=Path.Combine(store.Root,"captures");var handle=dispatcher.Handle;
        var menu=new ContextMenuStrip();menu.Items.Add(new ToolStripMenuItem("@@title@@ · Windows "+Program.Version){Enabled=false});status.Enabled=false;menu.Items.Add(status);
        stop.Enabled=false;stop.Click+=(s,e)=>{StopAll();};menu.Items.Add(stop);
        menu.Items.Add("Переподключить",null,(s,e)=>{if(transport!=null)transport.Reconnect();});
        var browsers=new ToolStripMenuItem("Подключить браузер…");foreach(string name in BrowserIdentity.Supported){string selected=name;browsers.DropDownItems.Add(BrowserIdentity.DisplayName(name),null,(s,e)=>{try{if(browser==null)throw new OperationRefused("activate_first");browser.SetupLocal(selected);MessageBox.Show("Локальный канал подключён. Добавьте собственное расширение @@gen@@ в выбранном браузере.","@@title@@");}catch{MessageBox.Show("Не удалось подключить браузер. Проверьте установку браузера и завершите активную задачу.","@@title@@");}});}menu.Items.Add(browsers);
        menu.Items.Add(new ToolStripSeparator());
        updater=new WindowsUpdater(store,ReserveForUpdate,ResumeMaintenance);menu.Items.Add(updater.CheckItem);menu.Items.Add(updater.InstallItem);menu.Items.Add(updater.NoteItem);
        menu.Items.Add(new ToolStripSeparator());menu.Items.Add("Выход",null,(s,e)=>ExitThread());
        baseIcon=Icon.ExtractAssociatedIcon(ProcessImage())??(Icon)SystemIcons.Application.Clone();tray.Icon=baseIcon;updater.Changed=UpdateBadge;tray.Text="@@title@@";tray.ContextMenuStrip=menu;tray.Visible=true;
        desktop.Changed=UpdateStop;
        SystemEvents.SessionSwitch+=SessionSwitch;
        SystemEvents.DisplaySettingsChanged+=DisplayChanged;SystemEvents.PowerModeChanged+=PowerChanged;
        control=new LocalControl(OnUIAsync,()=>{if(!ReserveMaintenance())return false;shutdownRequested=true;return true;},ExitThread,MaintenanceSnapshot,MaintenanceAction,PrepareUpdate);
        UI(async()=>await updater.Tick());
        var saved=store.Get("connection");
        if(saved==null)ShowActivation();else Start(Config.Read(saved));
    }
    Dictionary<string,object> MaintenanceSnapshot(){return J.Obj("version",Program.Version,"build",Program.Build,"connected",transport!=null&&transport.Connected,"active",desktop.Active||browser!=null&&browser.ActiveCount>0,"browser",browser==null?J.Obj():browser.Snapshot(),"updates",updater.Snapshot());}
    Dictionary<string,object> MaintenanceAction(string type){if(type=="check_updates")updater.RequestCheck();else if(type=="install_update")updater.RequestInstall();else throw new OperationRefused("unsupported_maintenance_action");return MaintenanceSnapshot();}
    void UI(Action action){if(!exiting&&!dispatcher.IsDisposed)try{dispatcher.BeginInvoke(action);}catch(InvalidOperationException){}}
    Task<Dictionary<string,object>> OnUI(Func<Dictionary<string,object>> action) {
        var t=new TaskCompletionSource<Dictionary<string,object>>();
        UI(()=>{try{t.SetResult(action());}catch(Exception e){t.SetException(e);}});return t.Task;
    }
    Task<Dictionary<string,object>> OnUIAsync(Func<Task<Dictionary<string,object>>> action) {
        var t=new TaskCompletionSource<Dictionary<string,object>>();
        if(exiting||dispatcher.IsDisposed){t.SetException(new OperationRefused("app_exiting"));return t.Task;}
        UI(async()=>{try{t.SetResult(await action());}catch(Exception e){t.SetException(e);}});return t.Task;
    }
    void ShowActivation() {
        var form=new Form {Text="Подключить @@acc@@",ClientSize=new Size(370,156),FormBorderStyle=FormBorderStyle.FixedDialog,MaximizeBox=false,MinimizeBox=false,StartPosition=FormStartPosition.CenterScreen};
        var label=new Label {Text="Введите код подключения из 6 символов",Location=new Point(20,18),Size=new Size(330,30)};
        var input=new TextBox {Location=new Point(20,52),Width=330,MaxLength=12};
        var button=new Button {Text="Подключить",Location=new Point(220,100),Size=new Size(130,32)};form.Controls.AddRange(new Control[]{label,input,button});form.AcceptButton=button;
        button.Click+=async(s,e)=>{
            button.Enabled=false;input.Enabled=false;
            try{var c=await Enrollment.Activate(store,input.Text);form.Close();Start(c);}
            catch{label.Text="Не удалось подключить. Проверьте код и интернет.";button.Enabled=true;input.Enabled=true;}
        };
        var formIcon=(Icon)baseIcon.Clone();form.Icon=formIcon;form.FormClosed+=(s,e)=>formIcon.Dispose();
        form.Show();status.Text="Нужен код подключения";
    }
    void Start(Config c) {
        config=c;jobs=new Jobs(c);transport=new Transport(c,store);streams=new Streams(c,transport);
        if(maintenance)transport.ReserveIdle();
        browser=new BrowserBroker(UI,OnUIAsync,desktop,transport,store);browser.Changed=UpdateStop;
        foreach(string name in BrowserIdentity.Supported)if(File.Exists(Path.Combine(store.Root,"native-hosts",name+".json")))try{browser.SetupLocal(name);}catch{}
        desktop.ConnectionCurrent=transport.IsCurrent;
        transport.Status=text=>UI(()=>{status.Text=text;tray.Text="@@title@@ · "+text.Substring(0,Math.Min(40,text.Length));});
        transport.Execute=async (p,epoch)=>{
            if(J.S(p,"op").StartsWith("browser_",StringComparison.Ordinal))return await browser.Execute(p,epoch);
            if(J.S(p,"op")=="computer_screenshot")return await OnUIAsync(()=>desktop.Screenshot(p,epoch));
            if(J.S(p,"op").StartsWith("computer_",StringComparison.Ordinal))return await OnUI(()=>desktop.Execute(p,epoch));
            return await Task.Run(()=>jobs.Execute(p));
        };
        transport.Disconnected=()=>{streams.Retire();UI(StopAll);};
        transport.Event=(message,epoch)=>{
            if(J.S(message,"type").StartsWith("stream_",StringComparison.Ordinal)){streams.Handle(message,epoch);return;}

        };
        Task.Run(()=>transport.Run());
    }
    void UpdateStop(){stop.Enabled=desktop.Active||browser!=null&&browser.ActiveCount>0;}
    static string ProcessImage(){return System.Diagnostics.Process.GetCurrentProcess().MainModule.FileName;}
    void UpdateBadge(bool available){
        if(!available){tray.Icon=baseIcon;if(badgeIcon!=null){badgeIcon.Dispose();badgeIcon=null;}return;}
        using(var image=new Bitmap(baseIcon.ToBitmap(),16,16)){
            using(var g=Graphics.FromImage(image)){g.SmoothingMode=System.Drawing.Drawing2D.SmoothingMode.AntiAlias;g.FillEllipse(Brushes.White,9,9,7,7);g.FillEllipse(Brushes.DodgerBlue,10,10,6,6);}
            IntPtr h=image.GetHicon();Icon next;try{next=(Icon)Icon.FromHandle(h).Clone();}finally{DestroyIcon(h);}var old=badgeIcon;badgeIcon=next;tray.Icon=next;if(old!=null)old.Dispose();
        }
    }
    bool ReserveForUpdate(){if(shutdownRequested)return false;if(transport!=null)transport.ReserveUpdate();maintenance=true;return true;}
    async Task<bool> PrepareUpdate(){
        if(shutdownRequested)return false;ReserveForUpdate();StopAll();if(streams!=null)streams.Retire();if(jobs!=null)jobs.StopForUpdate();
        if(transport!=null)await transport.DrainForUpdate();shutdownRequested=true;return true;
    }
    bool ReserveMaintenance(){
        if(shutdownRequested)return false;if(transport!=null&&!transport.ReserveIdle())return false;
        if(desktop.Active||browser!=null&&browser.ActiveCount>0||streams!=null&&streams.ActiveCount!=0){if(transport!=null&&!maintenance)transport.Resume();return false;}
        maintenance=true;return true;
    }
    void ResumeMaintenance(){if(shutdownRequested)return;maintenance=false;if(transport!=null)transport.Resume();}
    void StopAll(){if(browser!=null)browser.StopAll();desktop.Stop();}
    void SessionSwitch(object sender,SessionSwitchEventArgs e){if(e.Reason==SessionSwitchReason.SessionLock||e.Reason==SessionSwitchReason.ConsoleDisconnect||e.Reason==SessionSwitchReason.RemoteDisconnect)UI(StopAll);}
    void DisplayChanged(object sender,EventArgs e){UI(StopAll);}
    void PowerChanged(object sender,PowerModeChangedEventArgs e){if(e.Mode==PowerModes.Suspend)UI(StopAll);}
    protected override void ExitThreadCore(){
        if(exiting)return;exiting=true;SystemEvents.SessionSwitch-=SessionSwitch;SystemEvents.DisplaySettingsChanged-=DisplayChanged;SystemEvents.PowerModeChanged-=PowerChanged;if(updater!=null)updater.Dispose();if(control!=null)control.Dispose();if(streams!=null)streams.Dispose();desktop.Dispose();if(browser!=null)browser.Dispose();if(transport!=null)transport.Dispose();tray.Visible=false;tray.Dispose();if(badgeIcon!=null)badgeIcon.Dispose();if(baseIcon!=null)baseIcon.Dispose();dispatcher.Dispose();base.ExitThreadCore();
    }
}
}

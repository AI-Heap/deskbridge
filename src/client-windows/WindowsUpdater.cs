using System;
using System.IO;
using System.Diagnostics;
using System.Threading.Tasks;
using System.Windows.Forms;
using System.Collections.Generic;

namespace @@stem@@Windows {
public sealed class WindowsUpdater : IDisposable {
    readonly Store store;readonly Func<bool> reserve;readonly Action resume;readonly Timer timer=new Timer {Interval=60000};
    public readonly ToolStripMenuItem CheckItem=new ToolStripMenuItem("Проверить обновления…"),InstallItem=new ToolStripMenuItem(),NoteItem=new ToolStripMenuItem();
    public Action<bool> Changed;WindowsRelease release;bool checking,downloading,installerOpen;int highest;double last;
    public WindowsUpdater(Store store,Func<bool> reserve,Action resume){
        this.store=store;this.reserve=reserve;this.resume=resume;var saved=store.Get("updates")??J.Obj();highest=checked((int)J.N(saved,"highest",Program.Build));last=J.N(saved,"last",0);
        NoteItem.Enabled=false;NoteItem.Visible=false;InstallItem.Visible=false;CheckItem.Click+=async(s,e)=>await Check(true);InstallItem.Click+=async(s,e)=>await Install();timer.Tick+=async(s,e)=>await Tick();timer.Start();
    }
    public async Task Tick(){if(last==0||last>J.Now||J.Now-last>=21600)await Check(false);}
    void Save(){store.Put("updates",J.Obj("highest",highest,"last",last));}
    public async Task Check(bool manual){
        if(checking||downloading||installerOpen)return;checking=true;CheckItem.Enabled=false;last=J.Now;Save();if(manual){NoteItem.Visible=true;NoteItem.Text="Проверка обновлений…";}
        try{
            var candidate=WindowsRelease.Verify(await WindowsReleaseNetwork.Manifest());WindowsRelease.HighWater(candidate,Program.Build,highest);highest=Math.Max(highest,candidate.Build);Save();
            if(candidate.Minimum>Environment.OSVersion.Version.Build){if(manual)NoteItem.Text="Для этой версии нужна более новая Windows";return;}
            release=candidate.Build>Program.Build?candidate:null;InstallItem.Visible=release!=null;InstallItem.Text=release==null?"":"Установить версию "+release.Version+"…";if(Changed!=null)Changed(release!=null);
            if(manual)NoteItem.Text=release==null?"Установлена актуальная версия":"Доступно обновление";
        }catch{if(manual)NoteItem.Text="Сейчас не удалось проверить обновления";}
        finally{checking=false;CheckItem.Enabled=true;}
    }
    async Task Install(){
        if(installerOpen){installerOpen=false;resume();InstallItem.Text="Установить версию "+(release==null?"":release.Version)+"…";NoteItem.Text="Работа продолжена";return;}
        if(release==null||checking||downloading)return;downloading=true;InstallItem.Enabled=false;CheckItem.Enabled=false;NoteItem.Visible=true;NoteItem.Text="Загрузка обновления…";
        try{
            var selected=release;WindowsRelease.HighWater(selected,Program.Build,highest);string file=await WindowsReleaseNetwork.Download(selected,store);
            if(!reserve()){NoteItem.Text="Завершите текущие задачи и управление, затем повторите установку";return;}
            try{Process.Start(new ProcessStartInfo(file,WindowsInstall.StateArguments(store.Root)){UseShellExecute=true});installerOpen=true;InstallItem.Text="Продолжить работу";NoteItem.Text="Установщик открыт. Если отмените установку, продолжите работу здесь.";}
            catch{resume();throw;}
        }catch{NoteItem.Text="Обновление не установлено. Проверку можно повторить позже.";}
        finally{downloading=false;InstallItem.Enabled=true;CheckItem.Enabled=true;}
    }
    public Dictionary<string,object> Snapshot(){return J.Obj("checking",checking,"downloading",downloading,"installer_open",installerOpen,"available_version",release==null?"":release.Version,"available_build",release==null?0:release.Build,"highest",highest,"note",NoteItem.Text);}
    public async void RequestCheck(){await Check(true);}
    public async void RequestInstall(){if(!installerOpen&&!downloading)await Install();}
    public void Dispose(){timer.Stop();timer.Dispose();}
}
}

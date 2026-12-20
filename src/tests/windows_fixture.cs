using System;
using System.IO;
using System.Drawing;
using System.Diagnostics;
using System.Windows.Forms;
using System.Web.Script.Serialization;
using System.Runtime.InteropServices;

// Separate harmless UI receiver. No network, control engine or user data.
public static class WindowsFixture {
    [DllImport("user32.dll")]static extern bool GetCursorPos(out Point point);
    [STAThread]public static void Main(string[] args) {
        if(args.Length!=1)return;
        string root=Path.GetFullPath(args[0]);Directory.CreateDirectory(root);
        Action<string> log=value=>File.AppendAllText(Path.Combine(root,"lifecycle.log"),DateTime.UtcNow.ToString("o")+" "+value+Environment.NewLine);
        Application.ThreadException+=(s,e)=>{log("UI_EXCEPTION "+e.Exception.GetType().Name);Application.Exit();};
        AppDomain.CurrentDomain.UnhandledException+=(s,e)=>log("UNHANDLED_EXCEPTION");
        AppDomain.CurrentDomain.ProcessExit+=(s,e)=>log("PROCESS_EXIT");
        log("STARTED");
        Application.EnableVisualStyles();Application.SetCompatibleTextRenderingDefault(false);
        var form=new Form {Text="@@stem@@ owned Windows test",ClientSize=new Size(480,240),StartPosition=FormStartPosition.CenterScreen};
        var label=new Label {Text="Count: 0",AccessibleName="@@stem@@ test count",Location=new Point(24,24),Size=new Size(400,28)};
        var text=new TextBox {AccessibleName="@@stem@@ test text",Location=new Point(24,70),Size=new Size(420,60),Multiline=true};
        var button=new Button {Text="@@stem@@ test button",AccessibleName="@@stem@@ test button",Location=new Point(24,160),Size=new Size(200,36)};
        form.Controls.AddRange(new Control[]{label,text,button});int count=0;
        Action save=()=>{
            // WM_CHAR delivers UTF-16 units individually: an emoji can briefly
            // expose a leading surrogate in TextChanged. Do not serialize that
            // intermediate edit, and never replace malformed final text silently.
            string current=text.Text;
            for(int i=0;i<current.Length;i++) {
                if(Char.IsHighSurrogate(current[i])){if(i+1==current.Length){log("PARTIAL_UTF16_DEFERRED");return;}if(!Char.IsLowSurrogate(current[++i]))throw new InvalidDataException("malformed_utf16");}
                else if(Char.IsLowSurrogate(current[i]))throw new InvalidDataException("malformed_utf16");
            }
            Point point;GetCursorPos(out point);var value=new {pid=Process.GetCurrentProcess().Id,window=form.Handle.ToInt64(),count=count,text=current,cursor_x=point.X,cursor_y=point.Y};
            string target=Path.Combine(root,"receiver-state.json"),temp=target+".tmp";
            File.WriteAllText(temp,new JavaScriptSerializer().Serialize(value));
            for(int attempt=0;;attempt++)try{if(File.Exists(target))File.Replace(temp,target,null);else File.Move(temp,target);break;}
            catch(IOException){if(attempt>=20)throw;System.Threading.Thread.Sleep(5);}
        };
        button.Click+=(s,e)=>{count++;label.Text="Count: "+count;save();};text.TextChanged+=(s,e)=>save();
        var timer=new Timer {Interval=1000};DateTime started=DateTime.UtcNow;
        timer.Tick+=(s,e)=>{if(File.Exists(Path.Combine(root,"stop-fixture"))||(DateTime.UtcNow-started).TotalMinutes>10){log("STOP_OR_TIMEOUT");form.Close();}};
        form.FormClosed+=(s,e)=>log("FORM_CLOSED "+e.CloseReason);
        form.Shown+=(s,e)=>{log("SHOWN");text.Focus();save();log("READY");timer.Start();};Application.Run(form);timer.Dispose();
    }
}

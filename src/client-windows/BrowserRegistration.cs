using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Collections;
using System.Collections.Generic;
using Microsoft.Win32;

namespace @@stem@@Windows {
// Per-user official NativeMessaging registration only. Does not change browser
// profiles, install extensions, change policy or overwrite a foreign host.
public static class BrowserRegistration {
    public static Dictionary<string,object> Setup(string browser,Store store){
        BrowserIdentity.Installed(browser);
        // Yandex Windows resolves native hosts through the Google registry key.
        // Keep its vendor manifest as the startup marker, and register the shared
        // Chrome host even when Chrome itself is not installed.
        string[] registrations=browser=="yandex"?new[]{"yandex","chrome"}:new[]{browser};
        string root=Path.Combine(store.Root,"native-hosts"),marker=Path.Combine(root,".@@lower@@-native-owned"),path=Path.Combine(root,browser+".json");
        if(Directory.Exists(root)&&((File.GetAttributes(root)&FileAttributes.ReparsePoint)!=0||!File.Exists(marker)&&Directory.EnumerateFileSystemEntries(root).Any()))throw new OperationRefused("foreign_native_host_directory_preserved");
        byte[] previous=null;if(File.Exists(path)){
            if((File.GetAttributes(path)&FileAttributes.ReparsePoint)!=0)throw new OperationRefused("native_manifest_reparse");previous=File.ReadAllBytes(path);var value=J.Parse(Encoding.UTF8.GetString(previous));
            object origins;if(J.S(value,"name")!=BrowserWire.Host||J.S(value,"type")!="stdio"||!value.TryGetValue("allowed_origins",out origins)||!((IEnumerable)origins).Cast<object>().Select(Convert.ToString).SequenceEqual(new[]{BrowserWire.Origin}))throw new OperationRefused("foreign_native_manifest_preserved");
        }
        var views=new[]{RegistryView.Registry32,RegistryView.Registry64};var old=new Dictionary<string,string>();var priorFiles=new Dictionary<string,byte[]>();
        foreach(string registration in registrations){string candidate=Path.Combine(root,registration+".json");if(candidate==path)priorFiles[candidate]=previous;else{byte[] bytes=File.Exists(candidate)?File.ReadAllBytes(candidate):null;if(bytes!=null){if((File.GetAttributes(candidate)&FileAttributes.ReparsePoint)!=0)throw new OperationRefused("native_manifest_reparse");var manifest=J.Parse(Encoding.UTF8.GetString(bytes));object allowed;if(J.S(manifest,"name")!=BrowserWire.Host||J.S(manifest,"type")!="stdio"||!manifest.TryGetValue("allowed_origins",out allowed)||!((IEnumerable)allowed).Cast<object>().Select(Convert.ToString).SequenceEqual(new[]{BrowserWire.Origin}))throw new OperationRefused("foreign_native_manifest_preserved");}priorFiles[candidate]=bytes;}
        string key=BrowserIdentity.RegistryPath(registration);
        foreach(var view in views)using(var hive=RegistryKey.OpenBaseKey(RegistryHive.CurrentUser,view))using(var existing=hive.OpenSubKey(key)){
            string value=existing==null?null:existing.GetValue(null) as string;
            if(existing!=null&&(value==null||!value.Equals(candidate,StringComparison.OrdinalIgnoreCase)))throw new OperationRefused("foreign_native_registration_preserved");old.Add(registration+":"+view,value);
        }
        }
        bool hadMarker=File.Exists(marker);Directory.CreateDirectory(root);
        try{
            if(!hadMarker)File.WriteAllText(marker,"@@stem@@ own native host v1");
            foreach(string registration in registrations){string candidate=Path.Combine(root,registration+".json"),key=BrowserIdentity.RegistryPath(registration);
            J.Atomic(candidate,Encoding.UTF8.GetBytes(J.Text(J.Obj("name",BrowserWire.Host,"description","@@name@@ own browser native host","path",BrowserIdentity.OwnImage,"type","stdio","allowed_origins",new[]{BrowserWire.Origin}))));
            foreach(var view in views)using(var hive=RegistryKey.OpenBaseKey(RegistryHive.CurrentUser,view))using(var target=hive.CreateSubKey(key))target.SetValue("",candidate,RegistryValueKind.String);
            }
        }catch{
            foreach(string registration in registrations)foreach(var view in views)try{string key=BrowserIdentity.RegistryPath(registration),prior=old[registration+":"+view];using(var hive=RegistryKey.OpenBaseKey(RegistryHive.CurrentUser,view)){if(prior==null)hive.DeleteSubKeyTree(key,false);else using(var target=hive.CreateSubKey(key))target.SetValue("",prior,RegistryValueKind.String);}}catch{}
            try{foreach(var entry in priorFiles){if(entry.Value!=null)J.Atomic(entry.Key,entry.Value);else File.Delete(entry.Key);}if(!hadMarker)File.Delete(marker);}catch{}throw;
        }
        return J.Obj("registered",true,"browser",browser,"manifest",path,"extensionId","@@extension_id@@","profile_unchanged",true);
    }
}
}

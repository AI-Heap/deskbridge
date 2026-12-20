using System;
using System.IO;
using System.Text;
using System.Linq;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Web.Script.Serialization;

namespace @@stem@@Windows {
public sealed class OperationRefused : Exception {public OperationRefused(string code):base(code){}}
public static class J {
    public static Dictionary<string,object> Obj(params object[] pairs) {
        var d=new Dictionary<string,object>(); for(int i=0;i<pairs.Length;i+=2)d.Add((string)pairs[i],pairs[i+1]); return d;
    }
    public static string Text(object value) {return new JavaScriptSerializer {MaxJsonLength=4*1024*1024,RecursionLimit=50}.Serialize(value);}
    public static Dictionary<string,object> Parse(string value) {
        if(Encoding.UTF8.GetByteCount(value)>4*1024*1024)throw new InvalidDataException("message_too_large");
        return new JavaScriptSerializer {MaxJsonLength=4*1024*1024,RecursionLimit=50}.Deserialize<Dictionary<string,object>>(value);
    }
    public static string S(Dictionary<string,object> d,string k,string fallback="") {object v;return d.TryGetValue(k,out v)&&v is string?(string)v:fallback;}
    public static double N(Dictionary<string,object>d,string k,double fallback) {
        object v;if(!d.TryGetValue(k,out v))return fallback;
        if(v is bool||v is string||v==null)throw new InvalidDataException("invalid_number");
        double n=Convert.ToDouble(v);if(Double.IsNaN(n)||Double.IsInfinity(n))throw new InvalidDataException("invalid_number");return n;
    }
    public static bool B(Dictionary<string,object>d,string k) {object v;return d.TryGetValue(k,out v)&&v is bool&&(bool)v;}
    public static double Now {get{return (DateTime.UtcNow-new DateTime(1970,1,1)).TotalSeconds;}}
    public static string Hash(byte[] b) {using(var sha=SHA256.Create())return BitConverter.ToString(sha.ComputeHash(b)).Replace("-","").ToLowerInvariant();}
    public static void Atomic(string path,byte[] data) {
        string tmp=path+"."+Guid.NewGuid().ToString("N")+".tmp";
        try {using(var s=new FileStream(tmp,FileMode.CreateNew,FileAccess.Write,FileShare.None)){s.Write(data,0,data.Length);s.Flush(true);}
            if(File.Exists(path))File.Replace(tmp,path,null);else File.Move(tmp,path);
        } finally {if(File.Exists(tmp))File.Delete(tmp);}
    }
}

public sealed class Store {
    public readonly string Root;
    public Store(string root) {
        Root=Path.GetFullPath(root);Directory.CreateDirectory(Root);
        var acl=new DirectorySecurity();acl.SetAccessRuleProtection(true,false);
        var sid=WindowsIdentity.GetCurrent().User;
        acl.AddAccessRule(new FileSystemAccessRule(sid,FileSystemRights.FullControl,InheritanceFlags.ContainerInherit|InheritanceFlags.ObjectInherit,PropagationFlags.None,AccessControlType.Allow));
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid,null),FileSystemRights.FullControl,InheritanceFlags.ContainerInherit|InheritanceFlags.ObjectInherit,PropagationFlags.None,AccessControlType.Allow));
        Directory.SetAccessControl(Root,acl);
    }
    public void Put(string name,Dictionary<string,object> value) {
        J.Atomic(Path.Combine(Root,name+".dpapi"),ProtectedData.Protect(Encoding.UTF8.GetBytes(J.Text(value)),null,DataProtectionScope.CurrentUser));
    }
    public Dictionary<string,object> Get(string name) {
        string path=Path.Combine(Root,name+".dpapi");if(!File.Exists(path))return null;
        return J.Parse(Encoding.UTF8.GetString(ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser)));
    }
    public void Remove(string name) {File.Delete(Path.Combine(Root,name+".dpapi"));}
}

public sealed class Config {
    public string Device,Token,Endpoint,BasicUser,BasicPassword,Workspace;
    public string[] Roots,TunnelHosts;
    public static Config Read(Dictionary<string,object>d) {
        var c=new Config();c.Device=J.S(d,"device_id");c.Token=J.S(d,"token");
        object values;if(!d.TryGetValue("endpoints",out values))throw new InvalidDataException("missing_endpoints");
        c.Endpoint=Convert.ToString(((System.Collections.IEnumerable)values).Cast<object>().First()).TrimEnd('/');
        var uri=new Uri(c.Endpoint);if(uri.Scheme!="https"||uri.UserInfo!=""||uri.Query!=""||uri.Fragment!="")throw new InvalidDataException("https_required");
        if(c.Device.Length==0||c.Token.Length==0)throw new InvalidDataException("missing_identity");
        c.BasicUser=J.S(d,"basic_user");c.BasicPassword=J.S(d,"basic_password");
        c.Workspace=J.S(d,"workspace",Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        c.Roots=d.TryGetValue("allowed_roots",out values)?((System.Collections.IEnumerable)values).Cast<object>().Select(Convert.ToString).ToArray():new[]{c.Workspace};
        c.TunnelHosts=d.TryGetValue("tunnel_hosts",out values)?((System.Collections.IEnumerable)values).Cast<object>().Select(Convert.ToString).ToArray():new[]{"127.0.0.1","::1","localhost"};
        c.PathFor(c.Workspace);return c;
    }
    public string PathFor(string path) {
        if(String.IsNullOrWhiteSpace(path)||path.IndexOf('\0')>=0||path.Contains(":" )&&!(path.Length>=3&&Char.IsLetter(path[0])&&path[1]==':'&&path[2]=='\\'))throw new InvalidDataException("invalid_path");
        string full=Path.GetFullPath(Path.IsPathRooted(path)?path:Path.Combine(Workspace,path));
        if(full.StartsWith("\\\\",StringComparison.Ordinal)||full.Substring(2).Contains(":"))throw new InvalidDataException("unsupported_path");
        bool ok=Roots.Any(r=>{string root=Path.GetFullPath(r).TrimEnd('\\');return full.Equals(root,StringComparison.OrdinalIgnoreCase)||full.StartsWith(root+"\\",StringComparison.OrdinalIgnoreCase);});
        if(!ok)throw new InvalidDataException("path_outside_roots");
        // Refuse reparse points, including existing ancestors of new files.
        string current=full;while(!String.IsNullOrEmpty(current)) {
            if((File.Exists(current)||Directory.Exists(current))&&(File.GetAttributes(current)&FileAttributes.ReparsePoint)!=0)throw new InvalidDataException("reparse_path_refused");
            current=Path.GetDirectoryName(current);
        }
        return full;
    }
    public string Basic {get{return "Basic "+Convert.ToBase64String(Encoding.UTF8.GetBytes(BasicUser+":"+BasicPassword));}}
}

public sealed class Journal {
    readonly Store store;readonly object gate=new object();Dictionary<string,object> entries;
    public Journal(Store store) {this.store=store;entries=store.Get("journal")??J.Obj();}
    static string ResultName(string id){return "job-"+J.Hash(Encoding.UTF8.GetBytes(id));}
    public Dictionary<string,object> Get(string id){lock(gate){
        object value;if(!entries.TryGetValue(id,out value))return null;var entry=new Dictionary<string,object>((Dictionary<string,object>)value);
        if(J.B(entry,"result_file")&&!J.B(entry,"acknowledged")){var result=store.Get(ResultName(id));if(result==null)throw new InvalidDataException("missing_durable_result");entry["result"]=result;}
        return entry;
    }}
    public void Record(string id,string state,Dictionary<string,object> result) {
        lock(gate){
            // Large unacknowledged screenshots/results have separate encrypted
            // files. They cannot exhaust the JSON index merely by overlapping.
            bool separate=state!="started";if(separate)store.Put(ResultName(id),result);
            entries[id]=J.Obj("state",state,"result",J.Obj(),"result_file",separate,"time",J.Now);store.Put("journal",entries);
        }
    }
    public void Ack(string id) {
        // The server ACK proves durable receipt. Keep the no-replay tombstone,
        // not potentially large command output / screen content forever.
        lock(gate){object value;if(entries.TryGetValue(id,out value)){var entry=(Dictionary<string,object>)value;entry["acknowledged"]=true;entry["result"]=J.Obj();store.Put("journal",entries);store.Remove(ResultName(id));}}
    }
    public KeyValuePair<string,object>[] All() {lock(gate)return entries.Select(e=>new KeyValuePair<string,object>(e.Key,new Dictionary<string,object>((Dictionary<string,object>)e.Value))).ToArray();}
}
}

using System;
using System.Net;
using System.Text;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Collections.Generic;

namespace @@stem@@Windows {
public static class Enrollment {
    public static async Task<Config> Activate(Store store,string input) {
        string code=new string(input.Where(c=>!Char.IsWhiteSpace(c)).ToArray()).ToUpperInvariant();
        if(code.Length!=6||code.Any(c=>!"23456789ABCDEFGHJKLMNPQRSTUVWXYZ".Contains(c)))throw new InvalidDataException("Нужен код из 6 букв и цифр");
        var pending=store.Get("pending-activation");
        if(pending==null||J.S(pending,"code")!=code){pending=J.Obj("code",code,"claim_secret",Guid.NewGuid().ToString("N")+Guid.NewGuid().ToString("N"));store.Put("pending-activation",pending);}
        byte[] body=Encoding.UTF8.GetBytes(J.Text(pending));
        var request=(HttpWebRequest)WebRequest.Create("@@activation@@/v1/activate");request.Method="POST";request.ContentType="application/json";request.ContentLength=body.Length;request.AllowAutoRedirect=false;request.Timeout=20000;request.ReadWriteTimeout=20000;
        using(var stream=await request.GetRequestStreamAsync())await stream.WriteAsync(body,0,body.Length);
        Dictionary<string,object> answer;
        using(var response=(HttpWebResponse)await request.GetResponseAsync())using(var stream=response.GetResponseStream())using(var data=new MemoryStream()) {
            byte[] buffer=new byte[4096];int n;while((n=await stream.ReadAsync(buffer,0,buffer.Length))>0){if(data.Length+n>65536)throw new InvalidDataException("activation_too_large");data.Write(buffer,0,n);}
            answer=J.Parse(Encoding.UTF8.GetString(data.ToArray()));
        }
        string home=Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        answer["workspace"]=home;answer["allowed_roots"]=new[]{home};answer["tunnel_hosts"]=new[]{"127.0.0.1","::1","localhost"};
        var config=Config.Read(answer);store.Put("connection",answer);store.Remove("pending-activation");return config;
    }
}
}

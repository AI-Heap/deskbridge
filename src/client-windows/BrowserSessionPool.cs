using System;
using System.Linq;
using System.Collections.Generic;

namespace @@stem@@Windows {
public sealed class BrowserSessionLease {
    public string Id,Connection;public int Epoch;public bool Multi,Active=true,Busy,Goal;
    public object Target;public DateTime Started,Seen;
}
// All calls run on the agent's UI dispatcher. Browser leases never own desktop HID.
public sealed class BrowserSessionPool {
    readonly Dictionary<string,BrowserSessionLease> items=new Dictionary<string,BrowserSessionLease>();
    readonly Action<BrowserSessionLease> validate,revoked;readonly Func<DateTime> clock;
    public const int Capacity=4;
    public BrowserSessionPool(Action<BrowserSessionLease> validate,Action<BrowserSessionLease> revoked,Func<DateTime> clock=null){this.validate=validate;this.revoked=revoked;this.clock=clock??(()=>DateTime.UtcNow);}
    public int Count {get{return items.Count;}}
    public BrowserSessionLease[] All {get{return items.Values.ToArray();}}
    public BrowserSessionLease Open(string connection,int epoch,bool multi,object target){
        if(items.Count>=Capacity)throw new OperationRefused("browser_session_capacity");
        if(items.Values.Any(s=>s.Connection==connection&&(!s.Multi||!multi)))throw new OperationRefused("extension_update_required_for_parallel_sessions");
        var item=new BrowserSessionLease {Id=Guid.NewGuid().ToString(),Connection=connection,Epoch=epoch,Multi=multi,Target=target,Started=clock(),Seen=clock()};validate(item);items.Add(item.Id,item);return item;
    }
    public BrowserSessionLease Get(string id,string connection,int epoch){
        BrowserSessionLease item;if(!items.TryGetValue(id,out item)||!item.Active||item.Connection!=connection||item.Epoch!=epoch)throw new OperationRefused("browser_session_mismatch");
        try{if((clock()-item.Started).TotalMinutes>=30||(clock()-item.Seen).TotalSeconds>=600)throw new OperationRefused("browser_session_expired");validate(item);}catch{End(id);throw;}
        item.Seen=clock();return item;
    }
    public void Begin(BrowserSessionLease item,bool goal){if(!item.Active||item.Busy)throw new OperationRefused("browser_session_busy");item.Busy=true;item.Goal=goal;}
    public void Complete(BrowserSessionLease item){item.Busy=false;item.Goal=false;if(item.Active)item.Seen=clock();}
    public bool End(string id){BrowserSessionLease item;if(!items.TryGetValue(id,out item))return false;items.Remove(id);item.Active=false;revoked(item);return true;}
    public void StopConnection(string connection){foreach(var item in All.Where(s=>s.Connection==connection))End(item.Id);}
    public void StopAll(){foreach(var item in All)End(item.Id);}
    public void Expire(){foreach(var item in All)try{if((clock()-item.Started).TotalMinutes>=30||(clock()-item.Seen).TotalSeconds>=600){End(item.Id);continue;}validate(item);}catch{End(item.Id);}}
}
}

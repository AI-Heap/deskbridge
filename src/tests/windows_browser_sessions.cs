using System;
using System.Linq;
using System.Collections.Generic;
using @@stem@@Windows;
class BrowserSessionsTest {
 static int checks;
 static void Check(bool value){if(!value)throw new Exception("check_"+checks);checks++;}
 static void Refuses(Action action){try{action();throw new Exception("expected_refusal");}catch(OperationRefused){checks++;}}
 static void Main(){
  DateTime now=DateTime.UtcNow;var revoked=new List<string>();var bad=new HashSet<string>();
  var pool=new BrowserSessionPool(s=>{if(bad.Contains(s.Id))throw new OperationRefused("lost_target");},s=>revoked.Add(s.Id),()=>now);
  var a=pool.Open("profile",1,true,null);var b=pool.Open("profile",1,true,null);Check(pool.Count==2);
  pool.Begin(a,true);pool.Begin(b,false);Check(a.Busy&&b.Busy);Refuses(()=>pool.Begin(a,false));
  Refuses(()=>pool.Get(a.Id,"wrong-profile",1));Refuses(()=>pool.Get(a.Id,"profile",2));Check(pool.Count==2);
  pool.End(a.Id);Check(!a.Active&&b.Active&&pool.Count==1&&revoked.SequenceEqual(new[]{a.Id}));pool.Complete(a);Check(!a.Active&&b.Busy);pool.Complete(b);Check(pool.Get(b.Id,"profile",1)==b);
  var c=pool.Open("other",1,true,null);pool.StopConnection("profile");Check(!b.Active&&c.Active);bad.Add(c.Id);pool.Expire();Check(!c.Active&&pool.Count==0);
  var legacy=pool.Open("legacy",2,false,null);Refuses(()=>pool.Open("legacy",2,true,null));var sibling=pool.Open("new",2,true,null);Check(pool.Count==2);pool.End(legacy.Id);Check(sibling.Active);
  now=now.AddSeconds(601);pool.Expire();Check(pool.Count==0&&!sibling.Active);
  for(int i=0;i<4;i++)pool.Open("many",3,true,null);Refuses(()=>pool.Open("fifth",3,true,null));pool.StopAll();Check(pool.Count==0);
  var longrun=pool.Open("profile",4,true,null);for(int i=0;i<3;i++){now=now.AddSeconds(590);pool.Get(longrun.Id,"profile",4);}now=now.AddSeconds(31);Refuses(()=>pool.Get(longrun.Id,"profile",4));Check(pool.Count==0);
  Console.WriteLine("{\"passed\":"+checks+",\"session_isolation\":true,\"capacity\":4}");
 }
}

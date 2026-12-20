using System;
using System.Collections.Generic;
namespace @@stem@@Windows {
public static class ProtocolValue {
    public static double Number(Dictionary<string,object> e,string key,double min,double max){
        double n=J.N(e,key,Double.NaN);
        if(Double.IsNaN(n)||Double.IsInfinity(n)||n<min||n>max)throw new OperationRefused("invalid_protocol_number");
        return n;
    }
}
}

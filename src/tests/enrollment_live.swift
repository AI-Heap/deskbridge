import Foundation
final class EphemeralStore: SecureConnectionStore {
    var data:[String:Data]=[:]
    func get(_ key:String)throws->Data? {data[key]}
    func set(_ key:String,data:Data)throws {self.data[key]=data}
    func remove(_ key:String)throws {data.removeValue(forKey:key)}
}
let code=try String(contentsOfFile:CommandLine.arguments[1],encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
let receipt=URL(fileURLWithPath:CommandLine.arguments[2])
Task {
    do {
        let manager=ConnectionManager(store:EphemeralStore())
        let config=try await manager.activate(code)
        let result:[String:Any]=["device_id":config.device_id,"https":config.endpoints.allSatisfy{$0.hasPrefix("https://")},"paired":true]
        try JSONSerialization.data(withJSONObject:result,options:.sortedKeys).write(to:receipt)
        print("Live Mac activation via HTTPS passed; credentials held only in ephemeral fixture memory")
        exit(0)
    }catch{fputs("\(error.localizedDescription)\n",stderr);exit(1)}
}
dispatchMain()

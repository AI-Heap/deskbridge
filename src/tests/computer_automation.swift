import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@main struct AutomationChecks {
    @MainActor static func main() async throws {
        var assertions = 0
        func expect(_ ok: Bool, _ message: String) { assertions += 1; if !ok { fatalError(message) } }
        func rejected(_ body: () throws -> Void) -> Bool { do { try body(); return false } catch { return true } }
        let good = try ComputerStepPlan(["steps": [["action":"type","text":"Привет🙂"],
            ["action":"key","key":"tab"],["action":"inspect"],
            ["action":"assert","path":["tree","value"],"equals":"Готово"]]])
        var calls = [String]()
        let receipt = await good.run(check: {}) { step in calls.append(step["action"] as! String);return ["tree":["value":"Готово"]] }
        expect(receipt["ok"] as? Bool == true && calls == ["type","key","inspect"], "ordered chain")
        expect(receipt["completed_steps"] as? Int == 4, "all checks counted")
        expect(rejected { _ = try ComputerStepPlan(["steps":[["action":"type","text":"first"],["action":"start"]]]) }, "lifecycle preflight")
        expect(rejected { _ = try ComputerStepPlan(["steps":[["action":"type","text":"first"],["action":"wait","seconds":31]]]) }, "all steps prevalidated")
        expect(rejected { _ = try ComputerStepPlan(["steps":[["action":"key","key":"tab","session":"other"]]]) }, "no authority substitution")
        let mismatch = try ComputerStepPlan(["steps":[["action":"inspect"], ["action":"assert","path":["value"],"equals":"wanted"], ["action":"type","text":"must not run"]]])
        calls.removeAll()
        let failed = await mismatch.run(check: {}) { step in calls.append(step["action"] as! String);return ["value":"wrong"] }
        expect(failed["ok"] as? Bool == false && failed["failed_index"] as? Int == 1 && calls == ["inspect"], "stop at mismatch")
        let two = try ComputerStepPlan(["steps":[["action":"type","text":"one"],["action":"type","text":"two"]],"timeout_seconds":1.0])
        var active=true
        calls.removeAll()
        let stopped = await two.run(check: { if !active { throw AutomationError.invalid("stopped") } }) { step in
            calls.append(step["text"] as! String);active=false;return ["done":true]
        }
        expect(stopped["ok"] as? Bool == false && calls == ["one"] && stopped["outcome_uncertain"] as? Bool == true, "no late input or replay")
        var now = 0.0
        calls.removeAll()
        let timed = await two.run(check: {}, clock: {now}) { step in calls.append(step["text"] as! String);now=2;return [:] }
        expect(timed["ok"] as? Bool == false && calls == ["one"], "deadline blocks next step")
        let flow = try ComputerStepPlan(["steps":[["action":"inspect"],
            ["action":"if","path":["ready"],"equals":true,
             "then":[["action":"repeat","count":3,"steps":[["action":"key","key":"tab"]]]],
             "else":[["action":"type","text":"wrong-branch"]]]]])
        calls.removeAll()
        let flowed = await flow.run(check: {}) { step in calls.append(step["action"] as! String);return ["ready":true] }
        expect(flowed["ok"] as? Bool == true && calls == ["inspect","key","key","key"], "bounded nested condition and loop")
        expect(flowed["completed_steps"] as? Int == 6, "control flow counted")
        let otherwise = await flow.run(check: {}) { step in calls.append(step["action"] as! String);return ["ready":false] }
        expect(otherwise["ok"] as? Bool == true && calls.last == "type", "else branch")
        expect(rejected { _ = try ComputerStepPlan(["steps":[["action":"repeat","count":64,"steps":[["action":"key","key":"tab"]]]]]) }, "expanded budget preflight")
        expect(rejected { _ = try ComputerStepPlan(["steps":[["action":"if","path":["ready"],"equals":true,"then":[],"else":[["action":"start"]]]]]) }, "inactive branch preflight")
        calls.removeAll()
        let absent = await flow.run(check: {}) { step in calls.append(step["action"] as! String);return [:] }
        expect(absent["ok"] as? Bool == false && calls == ["inspect"], "missing condition refuses instead of guessing")
        calls.removeAll();active=true
        let stoppedFlow = await flow.run(check: {if !active {throw AutomationError.invalid("stop")}}) { step in
            calls.append(step["action"] as! String);if calls.count == 2 {active=false};return ["ready":true]
        }
        expect(stoppedFlow["ok"] as? Bool == false && calls == ["inspect","key"], "Stop between repeated actions")
        let cache = ComputerObservationCache()
        func snapshot(_ ref: String, value: String="same", window: String="a", partial: Bool=false) -> [String:Any] {
            ["pid":1,"app":"Fixture","window_identity":window,"truncated":partial,
             "tree":["role":"AXWindow","children":[["role":"AXButton","ref":ref,"value":value]]]]
        }
        let full=try cache.observe(snapshot("@old:e1"));let base=full["snapshot_id"] as! String
        let delta=try cache.observe(snapshot("@new:e1"),since:base)
        expect((delta["changed"] as? [String:Any])?.isEmpty == true, "refs do not force full tree")
        expect((delta["refs"] as? [String:String])?["0/0"] == "@new:e1" && delta["refs_replace_all"] as? Bool == true, "unchanged nodes receive NEW refs")
        let changed=try cache.observe(snapshot("@next:e1",value:"changed"),since:base)
        expect((changed["changed"] as? [String:Any])?.count == 1, "only changed node")
        expect(rejected { _ = try cache.observe(snapshot("ref",window:"other"),since:base) }, "window binding")
        let partial=try cache.observe(snapshot("ref",partial:true),since:base)
        expect(partial["mode"] as? String == "full" && partial["removed"] == nil, "partial walk cannot claim removals")
        cache.clear()
        expect(rejected { try cache.validateBase(base) }, "no cross-session bases")
        let path=CommandLine.arguments[1]
        expect(rejected { _ = try CuaDriverRuntime(path:path+".missing",sessionLabel:"fixture") }, "missing dylib fails closed")
        let lib=dlopen(path,RTLD_NOW|RTLD_LOCAL)!
        typealias Count = @convention(c)(Int32)->Int32
        let count=unsafeBitCast(dlsym(lib,"fixture_count")!,to:Count.self)
        var runtime: CuaDriverRuntime? = try CuaDriverRuntime(path:path,sessionLabel:"fixture")
        let read=try await runtime!.call("get_window_state",arguments:["pid":123,"window_id":7,"include_screenshot":false])
        expect(read["snapshot_id"] as? String == "fixture", "real C ABI callback decoded")
        do { _ = try await runtime!.call("click",arguments:[:]);fatalError("must reject Cua input") } catch {}
        expect(count(0)==1 && count(1)==1, "no hidden input call; operation released")
        do {
            let captured = runtime!
            let pending=Task { @MainActor in try await captured.call("get_window_state",arguments:["pid":123,"window_id":7]) }
            try await Task.sleep(nanoseconds:5_000_000)
            runtime!.close()
            do { _=try await pending.value;fatalError("cancelled read must refuse") } catch {}
        }
        runtime=nil
        expect(count(1)==2 && count(2)==0 && count(3)==0, "cancel/release/destroy without leaked handles")
        print("PASS: \(assertions) portable automation/ABI assertions; no GUI, grants or input")
    }
}

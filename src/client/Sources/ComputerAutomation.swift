import Foundation

// Portable orchestration only. Input, permission and target checks remain in the
// selected driver. No JavaScript evaluation, shell, implicit fallback or replay.
enum AutomationError: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case let .invalid(s) = self { return s }; return nil }
}

struct ComputerStepPlan {
    let steps: [[String: Any]]
    let timeout: Double
    static let allowed: Set<String> = ["inspect", "observe", "move", "click", "type", "key", "scroll", "wait", "assert", "if", "repeat"]
    init(_ payload: [String: Any]) throws {
        guard let steps = payload["steps"] as? [[String: Any]], !steps.isEmpty, steps.count <= 64,
              JSONSerialization.isValidJSONObject(steps),
              try JSONSerialization.data(withJSONObject: steps).count <= 65536 else {
            throw AutomationError.invalid("Нужны 1–64 шага, не более 64 КБ")
        }
        let timeout = payload["timeout_seconds"] as? Double ?? 30
        guard timeout.isFinite, timeout >= 0.1, timeout <= 120 else {
            throw AutomationError.invalid("Срок цепочки должен быть от 0,1 до 120 секунд")
        }
        _ = try Self.validate(steps, depth: 0)
        self.steps = steps; self.timeout = timeout
    }
    private static func validate(_ steps: [[String: Any]], depth: Int) throws -> Int {
        guard depth <= 8, steps.count <= 64 else { throw AutomationError.invalid("Слишком глубокий или длинный сценарий") }
        var budget = 0
        for step in steps {
            budget += 1
            guard let action = step["action"] as? String, Self.allowed.contains(action),
                  step["op"] == nil, step["session"] == nil, step["engine"] == nil else {
                throw AutomationError.invalid("Недопустимый шаг или попытка сменить сессию/движок")
            }
            // Validate the whole plan before admitting the first input.
            if action == "type" {
                guard let text = step["text"] as? String, text.utf16.count <= 8192 else {
                    throw AutomationError.invalid("Неверный текст шага")
                }
            }
            if action == "key" {
                guard let key = step["key"] as? String, !key.isEmpty, key.count <= 80 else {
                    throw AutomationError.invalid("Неверная клавиша шага")
                }
            }
            if action == "wait" {
                guard let seconds = step["seconds"] as? Double, seconds.isFinite, seconds >= 0, seconds <= 30 else {
                    throw AutomationError.invalid("Ожидание должно быть от 0 до 30 секунд")
                }
            }
            if action == "move" || (action == "click" && step["ref"] == nil) {
                guard let x = step["x"] as? Double, let y = step["y"] as? Double, x.isFinite, y.isFinite else {
                    throw AutomationError.invalid("Нужны конечные координаты шага")
                }
            }
            if action == "assert" || action == "if" {
                guard let path = step["path"] as? [String], !path.isEmpty, path.count <= 20, step["equals"] != nil else {
                    throw AutomationError.invalid("Проверке нужны path и equals")
                }
            }
            if action == "if" {
                guard Set(step.keys).isSubset(of: ["action", "path", "equals", "then", "else"]),
                      let yes = step["then"] as? [[String: Any]],
                      step["else"] == nil || step["else"] is [[String: Any]] else {
                    throw AutomationError.invalid("Условию нужны then и необязательная else")
                }
                budget += max(try validate(yes, depth: depth+1), try validate(step["else"] as? [[String: Any]] ?? [], depth: depth+1))
            }
            if action == "repeat" {
                guard Set(step.keys).isSubset(of: ["action", "count", "steps"]),
                      let count = step["count"] as? Int, (1...64).contains(count),
                      let body = step["steps"] as? [[String: Any]], !body.isEmpty else {
                    throw AutomationError.invalid("Циклу нужны count от 1 до 64 и steps")
                }
                budget += count * (try validate(body, depth: depth+1))
            }
            guard budget <= 64 else { throw AutomationError.invalid("Сценарий может выполнить не более 64 шагов") }
        }
        return budget
    }
    private static func matches(_ previous: [String: Any], _ step: [String: Any]) throws -> Bool {
        var value: Any = previous
        for component in step["path"] as! [String] {
            if let dict = value as? [String: Any], let next = dict[component] { value = next }
            else if let array = value as? [Any], let n = Int(component), array.indices.contains(n) { value = array[n] }
            else { throw AutomationError.invalid("Проверяемое поле отсутствует") }
        }
        let expected = step["equals"]!
        if let a = value as? String, let b = expected as? String {
            return a.precomposedStringWithCanonicalMapping == b.precomposedStringWithCanonicalMapping
        }
        return try JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys]) ==
                   JSONSerialization.data(withJSONObject: [expected], options: [.sortedKeys])
    }

    @MainActor func run(check: () throws -> Void,
                        clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                        perform: ([String: Any]) async throws -> [String: Any]) async -> [String: Any] {
        let start = clock()
        var results: [[String: Any]] = []
        var previous: [String: Any] = [:]
        var pending = steps
        while !pending.isEmpty {
            let step = pending.removeFirst(), index = results.count
            let action = step["action"] as! String
            var admitted = false
            do {
                try Task.checkCancellation(); try check()
                guard clock() - start < timeout else { throw AutomationError.invalid("Срок цепочки истёк") }
                if action == "assert" {
                    guard try Self.matches(previous, step) else { throw AutomationError.invalid("Результат не совпадает с ожидаемым") }
                    results.append(["index": index, "action": action, "verified": true])
                } else if action == "if" {
                    let matched = try Self.matches(previous, step)
                    let branch = step[matched ? "then" : "else"] as? [[String: Any]] ?? []
                    pending.insert(contentsOf: branch, at: 0)
                    results.append(["index": index, "action": action, "matched": matched])
                } else if action == "repeat" {
                    let body = step["steps"] as! [[String: Any]], count = step["count"] as! Int
                    pending.insert(contentsOf: (0..<count).flatMap { _ in body }, at: 0)
                    results.append(["index": index, "action": action, "iterations": count])
                } else {
                    admitted = true
                    previous = try await perform(step)
                    try Task.checkCancellation(); try check()
                    guard clock() - start < timeout else { throw AutomationError.invalid("Срок цепочки истёк") }
                    results.append(["index": index, "action": action, "result": previous])
                }
            } catch {
                return ["ok": false, "completed_steps": results.count, "failed_index": index,
                        "outcome_uncertain": admitted && !["inspect", "observe", "wait"].contains(action),
                        "error": error.localizedDescription, "results": results, "replayed": false]
            }
        }
        return ["ok": true, "completed_steps": results.count, "results": results, "replayed": false]
    }
}

// Session-local, bounded snapshot cache. A delta always carries the complete NEW
// ref map; omitted unchanged elements must never authorize an old snapshot ref.
final class ComputerObservationCache {
    private struct Entry { let target: String; let nodes: [String: [String: Any]] }
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    func clear() { entries.removeAll(); order.removeAll() }
    func validateBase(_ since: String?) throws {
        if let since, entries[since] == nil { throw AutomationError.invalid("Снимок устарел; запросите полное наблюдение") }
    }
    func observe(_ snapshot: [String: Any], since: String? = nil) throws -> [String: Any] {
        try validateBase(since)
        guard let tree = snapshot["tree"] as? [String: Any] else { throw AutomationError.invalid("В наблюдении нет дерева") }
        let target = ["pid", "app", "window_identity"].map { String(describing: snapshot[$0] ?? "") }.joined(separator: "/")
        if let since, entries[since]?.target != target { throw AutomationError.invalid("Снимок другого приложения") }
        var nodes: [String: [String: Any]] = [:], refs: [String: String] = [:]
        var partial = snapshot["truncated"] as? Bool == true
        func walk(_ node: [String: Any], _ path: String, _ depth: Int) throws {
            guard depth <= 12, nodes.count < 500 else { throw AutomationError.invalid("Превышен размер дерева") }
            if node["truncated"] as? Bool == true { partial = true }
            var compact = node; compact.removeValue(forKey: "children")
            if let ref = compact.removeValue(forKey: "ref") as? String { refs[path] = ref }
            nodes[path] = compact
            for (index, child) in (node["children"] as? [[String: Any]] ?? []).enumerated() {
                try walk(child, path + "/" + String(index), depth + 1)
            }
        }
        try walk(tree, "0", 0)
        let id = UUID().uuidString
        var result: [String: Any] = ["snapshot_id": id, "mode": since == nil || partial ? "full" : "delta",
            "app": snapshot["app"] ?? "", "pid": snapshot["pid"] ?? 0,
            "refs": refs, "refs_replace_all": true, "truncated": partial]
        if let since, let old = entries[since], !partial {
            var changed: [String: [String: Any]] = [:]
            for (path, node) in nodes {
                let data = try JSONSerialization.data(withJSONObject: node, options: [.sortedKeys])
                let oldData = try old.nodes[path].map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                if data != oldData { changed[path] = node }
            }
            result["since"] = since; result["changed"] = changed
            result["removed"] = old.nodes.keys.filter { nodes[$0] == nil }.sorted()
        } else { result["nodes"] = nodes; if partial { result["since_status"] = "partial_read_full_output" } }
        entries[id] = Entry(target: target, nodes: nodes); order.append(id)
        while order.count > 8 { entries.removeValue(forKey: order.removeFirst()) }
        return result
    }
}

import Foundation

/// Standalone candidate. This is NOT a connection opener or a CuaDriverRuntime wrapper.
/// The trusted host owns authorization, the existing connection and its generation.
@MainActor final class CuaBrowser {
    static let upstreamRevision = "d9b030a10d4b2e95e627bde6c2066af4383f9afb"

    enum Failure: Error, Equatable {
        case invalidBinding, unsafeTransport, invalidInput, unsupportedType, unsupportedKey
        case stopped, busy, deadline, cancelled, transportUncertain
        case invalidResponse, unexpectedOutput, wrongTarget, staleRef, actionUnavailable
        case refused(String)
    }

    /// Only trusted host code may construct this; it is deliberately not Codable.
    /// bindEnvelope must be the result of get_browser_state for THIS pid/window/session,
    /// on THIS connection generation, not JSON supplied by an agent or web page.
    struct HostBinding: Sendable {
        let pid: Int32
        let windowID: UInt64
        let session: String
        let targetID: String
        let tabID: String
        let connectionGeneration: UUID

        init(pid: Int32, windowID: UInt64, session: String, selectedTabID: String,
             connectionGeneration: UUID, bindEnvelope: Data) throws {
            guard pid > 0, windowID > 0, CuaBrowser.validOpaque(session),
                  CuaBrowser.validOpaque(selectedTabID) else { throw Failure.invalidBinding }
            let value = try CuaBrowser.structured(bindEnvelope)
            guard value["mode"] as? String == "bind",
                  value["binding_quality"] as? String == "exact",
                  CuaBrowser.strictBool(value["mutation_allowed"]) == true,
                  let target = value["target_id"] as? String, CuaBrowser.validOpaque(target),
                  let tabs = value["tabs"] as? [[String: Any]], tabs.count <= 256,
                  tabs.filter({ $0["tab_id"] as? String == selectedTabID }).count == 1,
                  ["native_cdp_window", "embedded_single_page"].contains(value["binding_route"] as? String ?? "")
            else { throw Failure.invalidBinding }
            self.pid = pid; self.windowID = windowID; self.session = session
            targetID = target; tabID = selectedTabID; self.connectionGeneration = connectionGeneration
        }
    }

    /// An enforceable HOST contract, not an upstream option or user-grant flag.
    /// Existing CuaDriverRuntime cannot implement this yet. Do not assert it just
    /// because a DevTools port is open: upstream can connect/reconnect and prompt.
    enum TransportPolicy: Sendable { case unavailable, existingConnectionOnly }
    enum Tool: String, Sendable {
        case snapshot = "get_browser_state", click = "browser_click", scroll = "browser_pointer"
    }
    struct Request: Sendable {
        let tool: Tool
        let argumentsJSON: Data
        let binding: HostBinding
        let operationID: UUID
        let deadlineUptimeNanoseconds: UInt64
        fileprivate init(tool: Tool, argumentsJSON: Data, binding: HostBinding,
                         operationID: UUID, deadlineUptimeNanoseconds: UInt64) {
            self.tool = tool; self.argumentsJSON = argumentsJSON; self.binding = binding
            self.operationID = operationID; self.deadlineUptimeNanoseconds = deadlineUptimeNanoseconds
        }
    }
    enum TransportFailure: Error, Sendable { case unavailable, uncertain }
    struct Cancellation: Sendable {
        let cancel: @Sendable () -> Void
        init(_ cancel: @escaping @Sendable () -> Void) { self.cancel = cancel }
    }
    /// Must return promptly, invoke at most one operation, and enforce policy before
    /// dispatch AND throughout execution. Completion may be late or duplicated.
    /// Cancellation is best effort; it never proves an action did not occur.
    typealias Transport = @Sendable (Request, @escaping @Sendable (Result<Data, TransportFailure>) -> Void) -> Cancellation

    enum Action: String, Sendable { case click, type, scroll, pointer }
    struct Ref: Sendable {
        fileprivate let owner: UUID
        fileprivate let observation: UUID
        fileprivate let wire: String
        fileprivate let actions: Set<Action>
    }
    struct Element: Sendable {
        let ref: Ref
        let role: String
        let name: String
        let value: String?
        let visibility: String
        let actions: Set<Action>
    }
    struct Snapshot: Sendable {
        let id: String
        let title: String
        let url: String
        let outline: String
        let complete: Bool
        let elements: [Element]
        // No screenshots, paths, arbitrary response JSON, or continuation capabilities.
    }
    struct Receipt: Sendable {
        let tool: Tool
        /// Dispatch acknowledgement only. Caller must observe and verify the effect.
        let requiresObservation = true
    }
    enum Key: Sendable { case enter, tab, escape, backspace, delete, arrowLeft, arrowRight, arrowUp, arrowDown }

    let binding: HostBinding
    private let transport: Transport
    private let owner = UUID()
    private let expires: UInt64
    private var closed = false
    private var observation: UUID?
    private var observedAt: UInt64 = 0
    private var active: Pending?
    private var busyID: UUID?
    private struct Pending {
        let id: UUID
        let deadline: UInt64
        let continuation: CheckedContinuation<Data, Error>
        var cancellation: Cancellation?
        var timer: Task<Void, Never>?
    }

    init(binding: HostBinding, policy: TransportPolicy, lifetimeSeconds: Double = 600,
         transport: @escaping Transport) throws {
        guard policy == .existingConnectionOnly else { throw Failure.unsafeTransport }
        guard lifetimeSeconds.isFinite, lifetimeSeconds > 0, lifetimeSeconds <= 1800 else {
            throw Failure.invalidInput
        }
        self.binding = binding; self.transport = transport
        expires = Self.now + UInt64(lifetimeSeconds * 1_000_000_000)
    }

    /// Permanent local revocation. No rebind, reset, retry or session reacquisition.
    func stop() {
        closed = true; observation = nil
        if let pending = active { terminate(pending.id, .stopped) }
    }

    func snapshot(timeoutSeconds: Double = 5) async throws -> Snapshot {
        try ready()
        observation = nil // even a refused/failed refresh invalidates old refs
        var args = baseArguments()
        args["snapshot_format"] = "semantic_v2"; args["include_screenshot"] = false
        let data = try await invoke(.snapshot, args, timeoutSeconds: timeoutSeconds)
        do {
            let value = try Self.structured(data)
            try checkTarget(value)
            guard value["mode"] as? String == "snapshot",
                  let meta = value["snapshot"] as? [String: Any],
                  meta["format"] as? String == "semantic_v2",
                  let id = meta["id"] as? String, Self.validSnapshotID(id),
                  let complete = Self.strictBool(meta["complete"]),
                  let page = value["page"] as? [String: Any],
                  let title = page["title"] as? String, title.utf8.count <= 16_384,
                  let url = page["url"] as? String, url.utf8.count <= 16_384,
                  let outline = value["outline"] as? String, outline.utf8.count <= 131_072,
                  let refs = value["refs"] as? [[String: Any]], refs.count <= 512 else {
                throw Failure.invalidResponse
            }
            let generation = UUID()
            var seen = Set<String>()
            let elements = try refs.map { entry -> Element in
                guard let wire = entry["ref"] as? String,
                      wire.hasPrefix(id + ":"), Self.validRef(wire, snapshot: id),
                      seen.insert(wire).inserted,
                      let role = entry["role"] as? String, role.utf8.count <= 256,
                      let name = entry["name"] as? String, name.utf8.count <= 16_384,
                      let visibility = entry["visibility"] as? String, visibility.utf8.count <= 64,
                      let actions = entry["actions"] as? [String], actions.count <= 16,
                      entry["value"] == nil || entry["value"] is NSNull || entry["value"] is String
                else { throw Failure.invalidResponse }
                let text = entry["value"] as? String
                guard (text?.utf8.count ?? 0) <= 16_384 else { throw Failure.invalidResponse }
                // Unknown future action names do not grant a local capability.
                let allowed = Set(actions.compactMap(Action.init(rawValue:)))
                let ref = Ref(owner: owner, observation: generation, wire: wire, actions: allowed)
                return Element(ref: ref, role: role, name: name, value: text,
                               visibility: visibility, actions: allowed)
            }
            observation = generation; observedAt = Self.now
            return Snapshot(id: id, title: title, url: url, outline: outline,
                            complete: complete, elements: elements)
        } catch {
            // A read refusal may be observed again; malformed/wrong-route output is terminal.
            if case Failure.refused = error {} else { closed = true }
            throw error
        }
    }

    func click(_ ref: Ref, timeoutSeconds: Double = 5) async throws -> Receipt {
        try validate(ref, action: .click)
        return try await mutate(.click, ref: ref, extra: [:], timeoutSeconds: timeoutSeconds)
    }

    func scroll(_ ref: Ref, deltaX: Double = 0, deltaY: Double,
                timeoutSeconds: Double = 5) async throws -> Receipt {
        try validate(ref, action: .scroll)
        guard deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 2000, abs(deltaY) <= 2000,
              deltaX != 0 || deltaY != 0 else { throw Failure.invalidInput }
        return try await mutate(.scroll, ref: ref,
                                extra: ["action": "scroll", "delta_x": deltaX, "delta_y": deltaY],
                                timeoutSeconds: timeoutSeconds)
    }

    /// Pinned browser_type has no delivery_mode contract. Never send an ignored
    /// background field and describe it as enforcement. Newlines also submit.
    func type(_ text: String, into ref: Ref, replace: Bool = false) async throws -> Receipt {
        try validate(ref, action: .type)
        guard text.utf8.count <= 16_384,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else { throw Failure.invalidInput }
        throw Failure.unsupportedType
    }

    /// There is no typed browser_key in the pinned registry. Native press_key,
    /// legacy page, JS and newline-in-browser_type are deliberately not substitutes.
    func key(_ key: Key, on ref: Ref) async throws -> Receipt {
        try validate(ref, action: nil)
        throw Failure.unsupportedKey
    }

    private func mutate(_ tool: Tool, ref: Ref, extra: [String: Any], timeoutSeconds: Double) async throws -> Receipt {
        var args = baseArguments()
        args["ref"] = ref.wire; args["input_route"] = "trusted"; args["delivery_mode"] = "background"
        for (key, value) in extra { args[key] = value }
        // All writes consume the observation BEFORE dispatch. No reusable click capability.
        observation = nil
        do {
            let data = try await invoke(tool, args, timeoutSeconds: timeoutSeconds)
            let value = try Self.structured(data)
            try checkTarget(value)
            guard value["ref"] as? String == ref.wire,
                  value["route"] as? String == "trusted",
                  value["delivery_mode"] as? String == "background",
                  tool != .scroll || value["action"] as? String == "scroll" else {
                throw Failure.invalidResponse
            }
            return Receipt(tool: tool)
        } catch {
            // Even refusals may describe a partial effect. Never automatically replay.
            closed = true; observation = nil
            throw error
        }
    }

    private func baseArguments() -> [String: Any] {
        ["session": binding.session, "target_id": binding.targetID, "tab_id": binding.tabID]
    }
    private func checkTarget(_ value: [String: Any]) throws {
        guard value["target_id"] as? String == binding.targetID,
              value["tab_id"] as? String == binding.tabID else { throw Failure.wrongTarget }
    }
    private func ready() throws {
        guard !closed else { throw Failure.stopped }
        guard Self.now < expires else { closed = true; observation = nil; throw Failure.deadline }
        guard busyID == nil else { throw Failure.busy }
        guard !Task.isCancelled else { closed = true; observation = nil; throw Failure.cancelled }
    }
    private func validate(_ ref: Ref, action: Action?) throws {
        try ready()
        guard ref.owner == owner, ref.observation == observation,
              Self.now - observedAt <= 15_000_000_000 else { throw Failure.staleRef }
        if let action, !ref.actions.contains(action), !(action == .scroll && ref.actions.contains(.pointer)) {
            throw Failure.actionUnavailable
        }
    }
    private func invoke(_ tool: Tool, _ arguments: [String: Any], timeoutSeconds: Double) async throws -> Data {
        try ready()
        guard timeoutSeconds.isFinite, timeoutSeconds > 0, timeoutSeconds <= 10 else { throw Failure.invalidInput }
        let deadline = min(expires, Self.now + UInt64(timeoutSeconds * 1_000_000_000))
        let id = UUID()
        let request = Request(tool: tool, argumentsJSON: try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
                              binding: binding, operationID: id, deadlineUptimeNanoseconds: deadline)
        busyID = id
        defer { if busyID == id { busyID = nil } }
        let data = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard !Task.isCancelled else {
                    closed = true; observation = nil
                    continuation.resume(throwing: Failure.cancelled); return
                }
                active = Pending(id: id, deadline: deadline, continuation: continuation)
                let cancellation = transport(request) { [weak self] result in
                    Task { @MainActor in self?.complete(id, result) }
                }
                active?.cancellation = cancellation
                active?.timer = Task { [weak self] in
                    let now = Self.now
                    if deadline > now { try? await Task.sleep(nanoseconds: deadline - now) }
                    guard !Task.isCancelled else { return }
                    self?.terminate(id, .deadline)
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.terminate(id, .cancelled) }
        })
        guard !Task.isCancelled else { closed = true; observation = nil; throw Failure.cancelled }
        guard !closed else { throw Failure.stopped }
        guard Self.now < deadline else { closed = true; observation = nil; throw Failure.deadline }
        return data
    }
    private func complete(_ id: UUID, _ result: Result<Data, TransportFailure>) {
        guard let pending = active, pending.id == id else { return }
        guard Self.now < pending.deadline else { terminate(id, .deadline); return }
        if case .failure = result { terminate(id, .transportUncertain); return }
        active = nil; pending.timer?.cancel()
        switch result {
        case .success(let data): pending.continuation.resume(returning: data)
        case .failure: break
        }
    }
    private func terminate(_ id: UUID, _ failure: Failure) {
        guard busyID == id else { return }
        closed = true; observation = nil
        guard let pending = active, pending.id == id else { return }
        active = nil
        pending.timer?.cancel(); pending.cancellation?.cancel()
        pending.continuation.resume(throwing: failure)
    }

    nonisolated private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    nonisolated private static func validOpaque(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }
    nonisolated private static func validSnapshotID(_ value: String) -> Bool {
        value.first == "p" && decimal(String(value.dropFirst()))
    }
    nonisolated private static func decimal(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 20 && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
    nonisolated private static func validRef(_ value: String, snapshot: String) -> Bool {
        decimal(String(value.dropFirst(snapshot.count + 1)))
    }
    nonisolated private static func structured(_ data: Data) throws -> [String: Any] {
        guard data.count <= 1_048_576,
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.invalidResponse
        }
        try rejectOutputs(envelope, depth: 0)
        // Never parse arbitrary text content as a privileged result or expose its errors.
        guard let value = envelope["structuredContent"] as? [String: Any] else { throw Failure.invalidResponse }
        if value["status"] as? String == "refused",
           let refusal = value["refusal"] as? [String: Any],
           let code = refusal["code"] as? String, validOpaque(code) { throw Failure.refused(code) }
        for key in ["isError", "is_error"] where envelope[key] != nil {
            guard strictBool(envelope[key]) == false else { throw Failure.invalidResponse }
        }
        guard value["status"] as? String == "ok" else { throw Failure.invalidResponse }
        if let raw = envelope["content"] {
            guard let content = raw as? [[String: Any]],
                  content.allSatisfy({ $0["type"] as? String == "text" && $0["text"] is String })
            else { throw Failure.unexpectedOutput }
        }
        return value
    }
    // Foundation bridges JSON numbers to Bool via as? Bool; do not accept 0/1
    // as authorization or proof booleans. Re-decoding the scalar is portable.
    nonisolated private static func strictBool(_ value: Any?) -> Bool? {
        guard let value,
              let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return try? JSONDecoder().decode(Bool.self, from: bytes)
    }
    nonisolated private static func rejectOutputs(_ object: Any, depth: Int) throws {
        guard depth <= 32 else { throw Failure.invalidResponse }
        if let object = object as? [String: Any] {
            for (key, value) in object {
                let key = key.lowercased()
                guard key != "path", !key.hasSuffix("_path"), !key.contains("screenshot"),
                      key != "image", key != "data_base64" else { throw Failure.unexpectedOutput }
                try rejectOutputs(value, depth: depth + 1)
            }
        } else if let values = object as? [Any] {
            for value in values { try rejectOutputs(value, depth: depth + 1) }
        }
    }
}
